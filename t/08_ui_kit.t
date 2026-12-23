use v5.34;
use strict;
use warnings;
use utf8;
use feature "signatures";
no warnings "experimental::signatures";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use JSON::PP qw(decode_json encode_json);

use Lyn::Cli;
use Lyn::Ui::UiKit;
use Lyn::Runtime::Helpers ();
use Lyn::Compiler::FileCompiler;
use Lyn::Testing::AppTester;

my $has_node = `which node 2>/dev/null` ? 1 : 0;

sub run_cli (@args) {
    my ($out, $err) = ('', '');
    my $rc;
    {
        open my $o, '>', \$out;
        open my $e, '>', \$err;
        local *STDOUT = $o;
        local *STDERR = $e;
        local $SIG{__WARN__} = sub { print STDERR @_ };
        $rc = Lyn::Cli->run(@args);
    }
    return ($rc, $out, $err);
}

sub write_file ($path, $content) {
    my ($v, $d) = File::Spec->splitpath($path);
    make_path($d) unless -d $d;
    open my $fh, '>:encoding(UTF-8)', $path or die $!;
    print $fh $content;
    close $fh;
}

sub node_check ($js) {
    open my $pipe, '|-:encoding(UTF-8)', 'node', '--check' or die $!;
    print $pipe $js;
    return close($pipe);
}

# --- 1. Catalog: the four Lyn PHP components, each compiling to valid Perl + JS -------------------------------------
my $catalog = Lyn::Ui::UiKit->catalog;
is_deeply([ map { $_->{name} } @$catalog ], [qw(DataTable Pagination VirtualList CrudPanel)], 'catalog has the four built-in components');
for my $item (@$catalog) {
    ok(-f $item->{file}, "$item->{name}: source file ships with the module");
    my $c = Lyn::Compiler::FileCompiler->compile_file($item->{file});
    is_deeply([ map { $_->{name} } @{ $c->{components} } ], [ $item->{name} ], "$item->{name}: compiles to exactly its component");
    ok(eval "$c->{perl_code}; 1", "$item->{name}: generated Perl evaluates") or diag $@;
    my $js = $c->{js_browser_fn} . join('', values %{ $c->{js_components} });
    if ($item->{name} eq 'Pagination') {
        is($js, '', 'Pagination is static: 0 bytes of JavaScript');
    } elsif ($has_node) {
        ok(node_check("const __pe = {}, __lyn = {};\n$js"), "$item->{name}: generated JS passes node --check");
    }
}
is(Lyn::Ui::UiKit->find('datatable')->{name}, 'DataTable', 'find() is case-insensitive');

# --- 2. CLI: ui:list / ui:add into a fresh app ------------------------------------------------------------------------
my $tmp = tempdir(CLEANUP => 1);
my $app = File::Spec->catdir($tmp, 'app');
{
    my ($rc) = run_cli('new', $app);
    is($rc, 0, 'lynp new');
}
{
    my ($rc, $out) = run_cli('ui:list');
    is($rc, 0, 'ui:list exits 0');
    like($out, qr/DataTable\s+v1\.0\.0/, 'ui:list shows DataTable');
    like($out, qr/CrudPanel/, 'ui:list shows CrudPanel');
}
for my $name (qw(datatable Pagination VirtualList CrudPanel)) {
    my ($rc, $out) = run_cli('ui:add', $name, $app);
    is($rc, 0, "ui:add $name");
}
my $comp_dir = File::Spec->catdir($app, 'ui', 'components');
ok(-f File::Spec->catfile($comp_dir, "$_.lynp"), "$_.lynp installed in ui/components") for qw(DataTable Pagination VirtualList CrudPanel);
{
    my ($rc, undef, $err) = run_cli('ui:add', 'DataTable', $app);
    is($rc, 1, 'ui:add refuses to overwrite');
    like($err, qr/already exists.*--force/, 'overwrite message mentions --force');
    ($rc) = run_cli('ui:add', 'DataTable', $app, '--force');
    is($rc, 0, 'ui:add --force overwrites');
    ($rc, undef, $err) = run_cli('ui:add', 'Nope', $app);
    like($err, qr/Unknown UI component 'Nope'\. Available: DataTable, Pagination, VirtualList, CrudPanel/, 'unknown component lists the catalog');
}

# --- 3. SSR: the components render from a page --------------------------------------------------------------------------
write_file(File::Spec->catfile($app, 'ui', 'pages', 'index.lynp'), <<'LYNP');
sub Home() {
    my $cols = [ { key => 'id', label => 'ID' }, { key => 'name', label => 'Name' }, { key => 'score', label => 'Score' } ];
    my $rows = [ map { { id => $_, name => "Person $_", score => ($_ * 37) % 101 } } 1 .. 23 ];
    return (
        <main>
            <div id="dt"><DataTable rows={$rows} columns={$cols} per_page={10} title="People" /></div>
            <div id="crud"><CrudPanel title="Contacts" columns={[ { key => 'name', label => 'Name', required => 1 } ]} initial_rows={[ { id => 4, name => 'Ada' } ]} per_page={5} /></div>
            <div id="vl"><VirtualList rows={[ map { { id => $_, name => "Row $_" } } 1 .. 5000 ]} columns={[ { key => 'name', label => 'Name' } ]} height={300} row_height={30} /></div>
        </main>
    );
}
LYNP
write_file(File::Spec->catfile($app, 'ui', 'pages', 'posts.lynp'), <<'LYNP');
sub Posts() {
    my $page = int(Page->query('page') // 1);
    return <section><Pagination page={$page} last_page={12} total={235} per_page={20} base_url="/posts?page=" /></section>;
}
LYNP

my $t = Lyn::Testing::AppTester->from_dir($app, dev => 1);
$t->get('/')->assert_ok;
my $html = $t->body;
like($html, qr/\A<!DOCTYPE html>/, 'a JSX <html> layout is served with a doctype (standards mode)');
like($html, qr/data-pe-comp="DataTable"/, 'DataTable island rendered');
is(scalar(() = $html =~ /type="checkbox"/g), 10, 'DataTable SSR renders one page (10 rows)');
like($html, qr/Showing <strong><!--pe:t:\d+-->1<!--\/pe:t:\d+--><\/strong>–<strong><!--pe:t:\d+-->10<!--\/pe:t:\d+--><\/strong> of <strong><!--pe:t:\d+-->23<!--\/pe:t:\d+-->/, 'DataTable range summary');
like($html, qr/Page <strong><!--pe:t:\d+-->1<!--\/pe:t:\d+--><\/strong> \/ <!--pe:t:\d+-->3<!--\/pe:t:\d+-->/, 'DataTable page count');
like($html, qr/data-pe-comp="CrudPanel".*?>Ada<\/td>/s, 'CrudPanel renders initial rows');
like($html, qr/"next_id":5\b/, 'CrudPanel next id follows the highest existing id');
is(scalar(() = $html =~ />Row \d+</g), 17, 'VirtualList renders only the viewport + overscan (10 + 6 + 1 rows)');
like($html, qr/Window 1–17 of 5000/, 'VirtualList window summary');
like($html, qr/__pe\.fn\._dt_filter = /, 'browser helper shipped for DataTable');
like($html, qr/"name":"Person 23"/, 'DataTable rows travel to the browser as props');

$t->get('/posts?page=6')->assert_ok;
my $p = $t->body;
like($p, qr/Showing\s+<strong>101<\/strong>–<strong>120<\/strong> of <strong>235<\/strong>/, 'Pagination range summary');
like($p, qr/<a href="\/posts\?page=6" aria-current="page"/, 'Pagination marks the current page');
like($p, qr/<a href="\/posts\?page=5" rel="prev"/, 'Pagination prev link');
like($p, qr/<a href="\/posts\?page=12"/, 'Pagination last page link');
is(scalar(() = $p =~ /…/g), 2, 'Pagination shows both ellipses');
unlike($p, qr/data-pe-comp="Pagination"/, 'Pagination is not an island');
$t->get('/posts?page=99')->assert_ok->assert_see('aria-current="page"');
like($t->body, qr/>12<\/a><span[^>]*>Next<\/span>/, 'Pagination clamps past the last page');

# The helper functions each component's browser code relies on are shipped
{
    my $c = Lyn::Compiler::FileCompiler->compile_file(Lyn::Ui::UiKit->find('DataTable')->{file});
    my %pl = map { $_ => 1 } @{ $c->{meta}{DataTable}{pl} };
    ok($pl{$_}, "DataTable ships pl.$_") for qw(lc trim index sort_by slice min max);
}

# --- 4. Bundles: export / install round trip and refusals ----------------------------------------------------------------
my $src_dir = File::Spec->catdir($tmp, 'src');
my $badge = File::Spec->catfile($src_dir, 'Badge.lynp');
write_file($badge, "sub Badge(\$label = 'Perl') {\n    return <span class=\"badge\">{uc(\$label)} — ✓</span>;\n}\n");
my $out_json = File::Spec->catfile($tmp, 'dist', 'Badge.lyn-ui.json');
{
    my ($rc, $out) = run_cli('ui:export', $badge, "--out=$out_json", '--version=2.1.0', '--author=Lyn Team', '--tags=badge, ui');
    is($rc, 0, 'ui:export exits 0');
    like($out, qr/Components: Badge/, 'ui:export lists the components');
}
my $bundle = do { open my $fh, '<:raw', $out_json or die $!; local $/; decode_json(<$fh>) };
is($bundle->{schema}, 'lyn-ui/v1', 'bundle schema');
is($bundle->{lang}, 'lynp', 'bundle is tagged as Lyn Perl');
is($bundle->{version}, '2.1.0', 'bundle version');
is($bundle->{author}, 'Lyn Team', 'bundle author');
is_deeply($bundle->{tags}, [qw(badge ui)], 'bundle tags');
is_deeply($bundle->{components}, ['Badge'], 'bundle components');
like($bundle->{source}, qr/— ✓/, 'bundle source keeps UTF-8 text');
{
    my ($rc) = run_cli('ui:install', $out_json, $app);
    is($rc, 0, 'ui:install exits 0');
    my $installed = do { open my $fh, '<:encoding(UTF-8)', File::Spec->catfile($comp_dir, 'Badge.lynp') or die $!; local $/; <$fh> };
    my $orig = do { open my $fh, '<:encoding(UTF-8)', $badge or die $!; local $/; <$fh> };
    is($installed, $orig, 'installed source is identical to the exported one');
}

my %bad = (
    'not json'                                                                                => qr/Invalid \.lyn-ui\.json bundle/,
    encode_json({ schema => 'other' })                                                        => qr/Unsupported UI bundle schema/,
    encode_json({ schema => 'lyn-ui/v1', name => 'X', source => '<?php function X() {}' })    => qr/Lyn PHP \(\.lyn\) component/,
    encode_json({ schema => 'lyn-ui/v1', lang => 'ruby', name => 'X', source => 'x' })        => qr/Unsupported UI bundle language 'ruby'/,
    encode_json({ schema => 'lyn-ui/v1', lang => 'lynp', name => '../../evil', source => 'sub Evil() { return <b>x</b>; }' }) => qr/Invalid component name/,
    encode_json({ schema => 'lyn-ui/v1', lang => 'lynp', name => 'Broken', source => 'sub Broken() { return <b>x</i>; }' }) => qr/does not compile: .*Mismatched closing tag/,
    encode_json({ schema => 'lyn-ui/v1', lang => 'lynp', name => 'Helper', source => 'sub helper() { return 1; }' })        => qr/contains no Lyn components/,
    encode_json({ schema => 'lyn-ui/v1', lang => 'lynp', name => 'Empty' })                   => qr/missing component source/,
);
for my $json (sort keys %bad) {
    my $ok = eval { Lyn::Ui::UiKit->install($json, $comp_dir); 1 };
    ok(!$ok, 'refused: ' . substr($json, 0, 60));
    like($@, $bad{$json}, '  with a clear message');
}
ok(!-e File::Spec->catfile($tmp, 'evil.lynp') && !-e File::Spec->catfile($comp_dir, 'Broken.lynp'), 'refused bundles write nothing');
{
    my $ok = eval { Lyn::Ui::UiKit->export(File::Spec->catfile($tmp, 'nope.lynp')); 1 };
    like($@, qr/not found/, 'export of a missing file is refused');
    write_file(File::Spec->catfile($tmp, 'plain.lynp'), "sub helper() { return 1; }\n");
    $ok = eval { Lyn::Ui::UiKit->export(File::Spec->catfile($tmp, 'plain.lynp')); 1 };
    like($@, qr/No Lyn components/, 'export of a file without components is refused');
}
# Install validates by transpiling only: bundle code must not run during install
{
    my $marker = File::Spec->catfile($tmp, 'ran');
    my $evil = encode_json({ schema => 'lyn-ui/v1', lang => 'lynp', name => 'Sneaky',
        source => "BEGIN { open my \$f, '>', '$marker'; }\nsub Sneaky() { return <b>x</b>; }\n" });
    eval { Lyn::Ui::UiKit->install($evil, File::Spec->catdir($tmp, 'sneaky')) };
    ok(!-e $marker, 'install never executes bundle code');
}

# --- 5. Studio UI Kit API ----------------------------------------------------------------------------------------------------
{
    my $dev = Lyn::Testing::AppTester->from_dir($app, dev => 1);
    my $hdr = { 'X-Lyn-Studio' => '1' };
    $dev->get('/_lyn/studio/api/ui/catalog')->assert_ok;
    my $d = $dev->json_body;
    is($d->{componentsDir}, 'ui/components', 'Studio reports the components dir');
    is(scalar(grep { $_->{installed} } @{ $d->{catalog} }), 4, 'Studio sees the four installed components');
    ok((grep { $_ eq 'ui/pages/posts.lynp' } @{ $d->{files} }), 'Studio lists project .lynp files for export');

    $dev->post_json('/_lyn/studio/api/ui/add', { name => 'Pagination' })->assert_status(403);
    $dev->post_json('/_lyn/studio/api/ui/add', { name => 'Pagination' }, headers => $hdr)->assert_status(400)->assert_see('already exists');
    $dev->post_json('/_lyn/studio/api/ui/add', { name => 'Pagination', force => JSON::PP::true }, headers => $hdr)->assert_ok;
    is($dev->json_body->{path}, 'ui/components/Pagination.lynp', 'Studio add returns the relative path');

    $dev->post_json('/_lyn/studio/api/ui/export', { file => 'ui/pages/posts.lynp', version => '3.0.0' }, headers => $hdr)->assert_ok;
    is($dev->json_body->{bundle}{version}, '3.0.0', 'Studio export returns the bundle');
    for my $f ('../../../../etc/passwd', 'lyn.json', File::Spec->catfile($tmp, 'src', 'Badge.lynp')) {
        $dev->post_json('/_lyn/studio/api/ui/export', { file => $f }, headers => $hdr)->assert_status($f =~ /\.\./ ? 400 : 404);
        like($dev->json_body->{error}, $f =~ /\.\./ ? qr/Valid project \.lynp or \.lpl file/ : qr/Only \.lynp and \.lpl files of this project/, "Studio export refuses $f");
    }
    $dev->post_json('/_lyn/studio/api/ui/install', { bundle => $out_json }, headers => $hdr)->assert_status(400);
    like($dev->json_body->{error}, qr/JSON text/, 'Studio install takes JSON text, never a server path');
    my $json = encode_json({ %$bundle, name => 'Badge2', source => $bundle->{source} =~ s/Badge\(/Badge2(/r });
    $dev->post_json('/_lyn/studio/api/ui/install', { bundle => $json }, headers => $hdr)->assert_ok;
    is($dev->json_body->{path}, 'ui/components/Badge2.lynp', 'Studio install writes the component');
    $dev->get('/_lyn/studio')->assert_ok->assert_see('data-tab="ui"');
}

# --- 6. sort_by / slice behave the same on the server as in the browser ----------------------------------------------------
{
    my $rows = [ { n => '10' }, { n => '9' }, { n => 'b' }, { n => 'A' }, { n => undef }, { n => '2.5' } ];
    is(join(',', map { $_->{n} // 'u' } @{ Lyn::Runtime::Helpers::sort_by([ grep { defined $_->{n} && $_->{n} =~ /\d/ } @$rows ], 'n') }), '2.5,9,10', 'sort_by compares numbers numerically');
    is(join(',', map { $_->{n} } @{ Lyn::Runtime::Helpers::sort_by([ { n => 'b' }, { n => 'A' }, { n => 'c' } ], 'n', 'desc') }), 'c,b,A', 'sort_by compares strings case-insensitively, desc');
    is_deeply(Lyn::Runtime::Helpers::sort_by(undef, 'n'), [], 'sort_by of a non-array is empty');
    is_deeply(Lyn::Runtime::Helpers::slice([1 .. 10], 3, 4), [4 .. 7], 'slice offset/length');
    is_deeply(Lyn::Runtime::Helpers::slice([1 .. 10], -3), [8 .. 10], 'slice negative offset');
    is_deeply(Lyn::Runtime::Helpers::slice([1 .. 10], 8, 5), [9, 10], 'slice clamps at the end');
    is_deeply(Lyn::Runtime::Helpers::slice([1 .. 10], 12, 2), [], 'slice past the end is empty');
    is_deeply(Lyn::Runtime::Helpers::slice([1 .. 10], 2, -6), [3, 4], 'slice negative length');
    if ($has_node) {
        my $pl_src = do { open my $fh, '<:encoding(UTF-8)', 'runtime/perl.js' or die $!; local $/; <$fh> };
        $pl_src =~ s/;\s*\z//;
        my $js = "const pl = ($pl_src)({ php: {}, global: globalThis });\n"
            . "const r = [{n:'10'},{n:'9'},{n:'2.5'}];\n"
            . "console.log(JSON.stringify([pl.sort_by(r,'n').map(x=>x.n), pl.sort_by([{n:'b'},{n:'A'},{n:'c'}],'n','desc').map(x=>x.n),"
            . " pl.slice([1,2,3,4,5,6,7,8,9,10],3,4), pl.slice([1,2,3,4,5,6,7,8,9,10],-3), pl.slice([1,2,3,4,5,6,7,8,9,10],8,5),"
            . " pl.slice([1,2,3,4,5,6,7,8,9,10],12,2), pl.slice([1,2,3,4,5,6,7,8,9,10],2,-6)]));\n";
        my $file = File::Spec->catfile($tmp, 'pl.cjs');
        write_file($file, $js);
        my $res = decode_json(`node $file`);
        is_deeply($res, [ [qw(2.5 9 10)], [qw(c b A)], [4 .. 7], [8 .. 10], [9, 10], [], [3, 4] ], 'browser sort_by / slice match the server');
    }
}

# --- 7. Compiler fixes the components rely on --------------------------------------------------------------------------------
{
    my $c = Lyn::Compiler::FileCompiler->compile_source(<<'LYNP', file => 'fixes.lynp');
sub _pick($rows, $q = '') {
    return $rows if $q eq '';
    return [ grep { $_->{name} eq $q } @{$rows} ];
}

sub Fixes($rows = [], $cols = []) {
    my $dir   = state('asc');
    my $items = state([]);
    my $draft = state({});
    my $width = scalar(@{$cols}) + 1;
    my $label = 'Total';
    return (
        <div>
            <button onClick={sub {
                if ($dir eq 'asc') {
                    $dir = 'desc';
                } else {
                    $dir = 'asc';
                }
                $items = [ @{$items}, { %{$draft}, id => 7 } ];
            }}>Sort</button>
            <button onClick={sub { $dir = $dir eq 'asc' ? 'desc' : 'asc'; $draft = { %{$draft} }; $items = [ @{$items} ]; }}>Flip</button>
            {$dir eq 'asc' ? <td colspan={$width}>{$label}</td> : <td>{scalar(@{_pick($rows, $dir)})}</td>}
        </div>
    );
}
LYNP
    my $js = $c->{js_browser_fn} . $c->{js_components}{Fixes};
    like($js, qr/if \(\(__pe\.pl\.str\(\$q\) === ""\)\) \{ return \$rows; \}/, 'postfix `return X if Y` compiles to a guarded return');
    like($js, qr/if \(\(__pe\.pl\.str\(s\.dir\) === "asc"\)\) \{ s\.dir = "desc"; \} else \{ s\.dir = "asc"; \} s\.items = /, 'an if/else block ends its statement without a semicolon');
    like($js, qr/s\.dir = \(\(__pe\.pl\.str\(s\.dir\) === "asc"\) \? \("desc"\) : \("asc"\)\);/, '`$x = cond ? a : b` assigns the whole conditional');
    like($js, qr/s\.items = \[\.\.\.\(s\.items \?\? \[\]\), __pe\.php\.object\(\[\.\.\.__pe\.php\.entries\(s\.draft \?\? \{\}\), \["id", 7\]\]\)\]/, 'array and hash spreads copy and extend (a hash spread keeps its key order)');
    like($js, qr/s\.draft = __pe\.php\.object\(\[\.\.\.__pe\.php\.entries\(s\.draft \?\? \{\}\)\]\); s\.items = \[\.\.\.\(s\.items \?\? \[\]\)\];/, '`{ %{$h} }` and `[ @{$a} ]` make copies');
    # (locals that read no state are computed on the server and sent with the props: see docs/components.md)
    like($js, qr/"colspan": p\.width\b/, 'a prop-derived local is available to browser-rendered blocks');
    like($js, qr/__pe\.h\("td", \{[^}]*\}, p\.label\)/, 'a literal local is available to browser-rendered blocks');
    ok(node_check("const __pe = {}, __lyn = {};\n$js"), 'fixes compile to valid JS') if $has_node;
    my %pl = map { $_ => 1 } @{ $c->{meta}{Fixes}{pl} };
    ok($pl{grep} && $pl{scalar} && $pl{str}, 'pl helpers used only by browser functions (grep in _pick) ship with the component');
}
{
    # A prop-derived local that calls a server-only function stays server-side
    my $c = Lyn::Compiler::FileCompiler->compile_source(<<'LYNP', file => 'server_local.lynp');
sub load_name($id) {
    return Db->table('users')->find($id)->{name};
}

sub Profile($id = 1) {
    my $open = state(0);
    my $name = load_name($id);
    return <div><button onClick={sub { $open = !$open; }}>Toggle</button>{$open ? <b>{$name}</b> : ''}</div>;
}
LYNP
    unlike($c->{js_components}{Profile} . $c->{js_browser_fn}, qr/load_name|Db/, 'a function using Db-> stays on the server and is not inlined into browser code');
}

done_testing;
