use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use JSON::PP qw(decode_json);

use Lyn::Config;
use Lyn::Context;
use Lyn::Project;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Testing::AppTester;

sub write_files ($dir, %files) {
    for my $rel (sort keys %files) {
        make_path(dirname("$dir/$rel"));
        open my $fh, '>:encoding(UTF-8)', "$dir/$rel" or die $!;
        print $fh $files{$rel};
        close $fh;
    }
}

my $dir = tempdir(CLEANUP => 1);
write_files($dir,
    'ui/components/card.lynp' => <<'LYNP',
# A card with a title
sub Card($title, $count = 0, $children = '') {
    my $locale = context('locale', 'en');
    return <div><h2>{$title} ({$count})</h2>{$children}</div>;
}

sub Unused() { return <p>x</p>; }

sub format_total($n) {
    Lyn::Context->set('last_total', $n);
    return $n;
}
LYNP
    'ui/pages/layout.lynp' => <<'LYNP',
sub Layout($children = '') {
    my $cart = context('cart', []);
    return <main><span>{scalar(@{$cart})}</span>{$children}</main>;
}
LYNP
    'ui/pages/index.lynp' => <<'LYNP',
sub Home() {
    my $cart = context('cart', []);
    return (
        <section>
            <Card title="Cart" count={scalar(@{$cart})} permission="cart.view">
                <button onClick={sub { push @{$cart}, 1; }}>Add</button>
            </Card>
            {join('', map { <Card title={$_} /> } (1, 2))}
            <Missing />
        </section>
    );
}
LYNP
    'ui/pages/items/[id].lynp' => <<'LYNP',
params(id => 'int');
sub Item($id) {
    return <p>Item {$id}</p>;
}
LYNP
    'ui/reports.lynp' => <<'LYNP',
route('/reports');
sub Reports(@rest) {
    return <p>Reports</p>;
}
LYNP
    'bootstrap.pl' => "Lyn::Context->define('locale', default => 'en');\n1;\n",
);

my $project = Lyn::Project->new(Lyn::Config->new(root => $dir));

subtest 'graph: components, props, renders, pages, layouts and contexts' => sub {
    my $graph = $project->graph;
    is_deeply($graph->{problems}, [], 'no problems');
    my %by = map { $_->{id} => $_ } @{ $graph->{components} };
    is_deeply([ map { $_->{id} } @{ $graph->{components} } ], [qw(Card Unused Home Item Layout Reports)],
        'sorted by file, then line (format_total is a function, not a component)');

    my $card = $by{Card};
    is($card->{kind}, 'component', 'Card is a component');
    is($card->{file}, 'ui/components/card.lynp', 'file relative to the app root');
    is($card->{line}, 2, 'line of the sub');
    is_deeply($card->{props}, [
        { name => 'title',    type => '', required => JSON::PP::true,  default => undef },
        { name => 'count',    type => '', required => JSON::PP::false, default => '0' },
        { name => 'children', type => '', required => JSON::PP::false, default => "''" },
    ], 'props in order, with the defaults as written');
    is_deeply($card->{contexts}, [
        { id => 'client:locale', key => 'locale', kind => 'client', access => 'read', variable => '$locale' },
        { id => 'server:locale', key => 'locale', kind => 'server', access => 'read' },
    ], 'context() reads the value bootstrap.pl defines for the key');

    my $home = $by{Home};
    is($home->{kind}, 'page', 'a file under pages/ is a page');
    is($home->{route}, '/', 'its route');
    is_deeply($home->{layouts}, ['Layout'], 'the layout around it');
    is_deeply($home->{renders}, [
        { component => 'Card', tag => 'Card', props => [qw(title count children)], line => 5 },
        { component => 'Card', tag => 'Card', props => ['title'], line => 8 },
        { component => undef, tag => 'Missing', props => [], line => 9 },
    ], 'tags inside {...} count too; permission is a guard, not a prop; an unknown tag resolves to null');
    is_deeply($home->{contexts}, [{ id => 'client:cart', key => 'cart', kind => 'client', access => 'write', variable => '$cart' }],
        'a handler pushes onto it: a write');

    is($by{Layout}{kind}, 'layout', 'layout.lynp is a layout');
    is($by{Layout}{contexts}[0]{access}, 'read', 'the layout only reads the cart');
    is($by{Item}{route}, '/items/:id', 'a [param] file');
    is_deeply($by{Item}{props}, [{ name => 'id', type => 'int', required => JSON::PP::true, default => undef }], 'params(...) gives the type');
    is($by{Reports}{kind}, 'page', 'route(...) above a sub makes a page');
    is($by{Reports}{route}, '/reports', 'with that route');
    is_deeply($by{Reports}{layouts}, [], 'outside pages/: no layouts');
    is($by{Reports}{props}[0]{required}, JSON::PP::false, 'a list parameter is not required');
    is($by{Unused}{kind}, 'component', 'a component nothing renders is still drawn');

    my %ctx = map { $_->{id} => $_ } @{ $graph->{contexts} };
    is_deeply([ map { $_->{id} } @{ $graph->{contexts} } ], [qw(client:cart client:locale server:last_total server:locale)], 'contexts sorted by id');
    is($ctx{'client:cart'}{default}, '[]', 'the default as written');
    is_deeply($ctx{'client:cart'}{writers}, ['Home'], 'Home writes the cart');
    is_deeply([ sort @{ $ctx{'client:cart'}{readers} } ], [qw(Home Layout)], 'Home and Layout read it');
    is_deeply($ctx{'server:locale'}{writers}, ['bootstrap.pl'], 'bootstrap.pl defines locale');
    is_deeply($ctx{'server:locale'}{readers}, ['Card'], 'Card reads it');
    is_deeply($ctx{'server:last_total'}{writers}, ['format_total'], 'a server function sets a key');
};

subtest 'graph: a file that does not compile is reported, the rest is still drawn' => sub {
    write_files($dir, 'ui/components/broken.lynp' => "sub Broken() {\n    return <div>;\n}\n");
    my $graph = $project->graph;
    is(scalar @{ $graph->{problems} }, 1, 'one problem');
    is($graph->{problems}[0]{file}, 'ui/components/broken.lynp', 'in the broken file');
    ok($graph->{problems}[0]{line} >= 1, 'with its line');
    like($graph->{problems}[0]{message}, qr/\S/, 'and a message');
    is(scalar @{ $graph->{components} }, 6, 'the other components are still there');
    unlink "$dir/ui/components/broken.lynp";
};

# An error the project reports. Until it is mended, the picture has a box for each of them (studio-graph.js knows a
# component by its id, and draws two with one id in the same place)
subtest 'graph: components of one name in two folders' => sub {
    my $two = tempdir(CLEANUP => 1);
    write_files($two,
        'ui/components/A/Card.lynp' => "sub Card(\$title) { my \$c = context('cart', []); return <b>{\$title}</b>; }\n",
        'ui/components/B/Card.lynp' => "sub Card(\$other) { return <i>{\$other}<Leaf /></i>; }\n\nsub Deck() { return <Card other=\"x\" />; }\n",
        'ui/components/Leaf.lynp'   => "sub Leaf() { return <u>l</u>; }\n",
        'ui/pages/layout.lynp'      => "sub Layout(\$children = '') { return <main>{\$children}</main>; }\n",
        'ui/pages/index.lynp'       => "sub Index() { return <div><Card title=\"x\" /></div>; }\n",
        'ui/pages/users/layout.lynp' => "sub Layout(\$children = '') { return <aside>{\$children}</aside>; }\n",
        'ui/pages/users/index.lynp' => "sub Index() { return <p><Leaf /></p>; }\n",
    );
    my $graph = Lyn::Project->new(Lyn::Config->new(root => $two))->graph;
    my %by = map { $_->{id} => $_ } @{ $graph->{components} };
    my ($card, $layout, $index) = ('Card (ui/components/B/Card.lynp)', 'Layout (ui/pages/users/layout.lynp)', 'Index (ui/pages/users/index.lynp)');
    is_deeply([ sort keys %by ], [ sort 'Card', 'Layout', 'Index', 'Leaf', 'Deck', $card, $layout, $index ], 'each has an id of its own');
    is_deeply([ map { $by{$_}{name} } $card, $layout, $index ], [qw(Card Layout Index)], 'and its name');
    is_deeply([ map { [ map { $_->{component} } @{ $by{$_}{renders} } ] } 'Index', 'Deck', $card ], [ ['Card'], [$card], ['Leaf'] ], 'who renders which: that of the same file first');
    is_deeply([ map { $by{$_}{layouts} } 'Index', $index ], [ ['Layout'], [ 'Layout', $layout ] ], 'and which layouts are around a page');
    is_deeply([ map { $by{$_}{kind} } 'Card', $card, $layout, $index ], [qw(component component layout page)], 'of the right kind');
    is_deeply([ map { $_->{readers} } @{ $graph->{contexts} } ], [ ['Card'] ], 'only one of them reads the context');
    is_deeply([ map { "$_->{file}:$_->{line} $_->{message}" } @{ $graph->{problems} } ], [ map { "$_->[0]:1 <$_->[1]> is also defined at $_->[2]:1. Give one of them another name" }
        [ 'ui/components/B/Card.lynp', 'Card', 'ui/components/A/Card.lynp' ], [ 'ui/pages/users/index.lynp', 'Index', 'ui/pages/index.lynp' ], [ 'ui/pages/users/layout.lynp', 'Layout', 'ui/pages/layout.lynp' ] ], 'and the names are said to clash');

    return if system('node --version >/dev/null 2>&1') != 0;
    (my $here = File::Spec->rel2abs(__FILE__)) =~ s{/[^/]*\z}{};
    write_files($two, 'graph.json' => JSON::PP->new->encode($graph), 'draw.js' => <<'JS');
const fs = require('fs');
const [,, dom, script, data] = process.argv;
const page = require(dom).open('<!doctype html><html><head></head><body><div id="g"></div></body></html>', { fetch: () => ({}) });
page.run(fs.readFileSync(script, 'utf8') + '\n;LynGraph.mount(document.getElementById("g"), ' + fs.readFileSync(data, 'utf8') + ')');
page.all('[data-id]').filter(e => e.getAttribute('transform')).forEach(e => console.log(e.getAttribute('data-id') + '\t' + e.getAttribute('transform')));
process.exit(0);
JS
    open my $node, '-|', 'node', "$two/draw.js", "$here/js/pages/dom.js", "$here/../lib/Lyn/Dev/ui/studio-graph.js", "$two/graph.json" or die $!;
    my %at = map { chomp; split /\t/ } <$node>;
    close $node;
    is_deeply([ sort grep { !/^ctx:/ } keys %at ], [ sort keys %by ], 'the picture has a box for each');
    my %places = map { $_ => 1 } values %at;
    is(scalar keys %places, scalar keys %at, 'and no two in one place');
};

subtest 'Studio: the Components tab, the shared view and the endpoint' => sub {
    my $app = Lyn::Http::App->new(root => $dir, dev => 1, studio => 1);
    my $t   = Lyn::Testing::AppTester->new(app => $app);

    $t->get('/_lyn/studio', remote_addr => '127.0.0.1');
    is($t->status, 200, 'Studio page 200');
    like($t->body, qr/data-tab="graph">Components</, 'Studio has the Components tab');
    my $js = do {
        open my $fh, '<:raw', 'lib/Lyn/Dev/ui/studio-graph.js' or die $!;
        local $/;
        <$fh>;
    };
    ok(index($t->body, $js) >= 0, 'the page carries studio-graph.js unchanged');
    like($t->body, qr/window\.LynGraph = \{ mount, layout \};/, 'which defines LynGraph');
    like($t->body, qr/LynGraph\.mount\(box, data\)/, 'the tab hands the answer to LynGraph.mount');

    $t->get('/_lyn/studio/api/graph', remote_addr => '127.0.0.1');
    is($t->status, 200, 'GET /_lyn/studio/api/graph 200');
    my $data = decode_json($t->body);
    is(scalar(grep { $_->{kind} eq 'page' } @{ $data->{components} }), 3, 'the three pages');
    is_deeply($data->{problems}, [], 'no problems');

    my $remote = Lyn::Http::Request->new(method => 'GET', path => '/_lyn/studio/api/graph', remote_addr => '203.0.113.9');
    is($app->handle($remote)->status, 403, 'not from another machine');
};

Lyn::Context->reset;
done_testing;
