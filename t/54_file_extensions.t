use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use File::Find ();
use File::Temp qw(tempdir);
use JSON::PP ();
use LynTest::App qw(app_dir ask studio admin spew slurp quietly);
use Lyn::Cli;
use Lyn::Config;
use Lyn::Db;
use Lyn::Dev::PortInfo;
use Lyn::Http::App;
use Lyn::Lsp::Server;
use Lyn::Project;
use Lyn::SourceFile;
use Lyn::Ui::RemoteRegistry;
use Lyn::Ui::Scaffold;
use Lyn::Ui::UiKit;

# Source files end in .lynp or .lpl: both are read, side by side, and lyn.json says which one the generators write
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_SPLIT_ROLE)};
$ENV{LYN_APP_SECRET} = 'extensions-test-secret-0123456789abcdef';

sub page ($name, $body) { return "sub $name() { return <p>$body</p>; }\n" }
sub project ($dir) { return Lyn::Project->new(Lyn::Config->load($dir)) }
# What check says, a line for each problem
sub problems ($dir) { return join "\n", map { "$_->{file}: $_->{message}" } @{ project($dir)->check_all->{diagnostics} // [] } }
sub lynp (@argv) { return quietly(sub { Lyn::Cli->main(@argv) }) }
sub sources ($dir, $ext) {
    my @found;
    File::Find::find(sub { push @found, $File::Find::name =~ s{\A\Q$dir\E/}{}r if /\.\Q$ext\E\z/ }, $dir);
    return [ sort @found ];
}

subtest 'names' => sub {
    my %name = ('ui/pages/index.lynp' => 'index', 'ui/pages/index.lpl' => 'index', '/a.lynp/B.lpl' => 'B', 'Two.lynp.lpl' => 'Two.lynp', "K\xC3\xA4rtchen.lpl" => "K\xC3\xA4rtchen");
    for my $path (sort keys %name) {
        ok(Lyn::SourceFile->is($path), $path);
        is(Lyn::SourceFile->name($path), $name{$path}, 'and its name');
    }
    ok(!Lyn::SourceFile->is($_), "'$_' is none") for 'Card.pl', 'Card.pm', 'Card.lynp.bak', 'Card.lpl~', 'Card.lyn-ui.json', 'Card.LPL', 'lpl', '.lpl', '.lynp', 'ui/.lpl', 'Cardlpl', '', 'x.lynp/', "Card.lpl\n";
    is(Lyn::SourceFile->name('ui/Card.txt'), 'Card.txt', 'the name of another file');
    is(Lyn::SourceFile->without_extension('users/[id].lpl'), 'users/[id]', 'a path');
    is(Lyn::SourceFile->without_extension('a.lynp/b.txt'), 'a.lynp/b.txt', 'of another file');
};

subtest 'an app of both' => sub {
    my $dir = app_dir(
        'ui/pages/layout.lpl'      => "sub Layout(\$children = '') { return <html><head></head><body id=\"own\">{\$children}</body></html>; }\n",
        'ui/pages/index.lynp'      => "sub Home() { return <div><NewCard text=\"from lynp\" /></div>; }\n",
        'ui/pages/blog/[slug].lpl' => "sub Post(\$slug) { return <div><OldCard text={\$slug} /></div>; }\n",
        'ui/pages/not_found.lpl'   => page(Nowhere => 'nothing here'),
        'ui/api/time.lpl'          => "route('/api/time', methods => ['GET']);\nsub time_of() { return { at => 'now' }; }\n",
        'ui/components/NewCard.lpl'  => "sub twice(\$n) { return \$n * 2; }\nsub NewCard(\$text) { my \$n = state(1); return <b onClick={sub { \$n = twice(\$n); }}>new: {\$text} {\$n}</b>; }\n",
        'ui/components/OldCard.lynp' => "sub OldCard(\$text) { my \$n = state(1); return <b onClick={sub { \$n = twice(\$n); }}>old: {\$text} {\$n}</b>; }\n",
        'ui/components/notes.lpl.txt' => 'not a source',
    );
    is(problems($dir), '', 'no problems');
    my $app = Lyn::Http::App->from_dir($dir);
    is(scalar keys %{ $app->project->files }, 7, 'every source and nothing else');
    like(ask($app, GET => '/')->{body}, qr/id="own".*new: from lynp/s, 'a page and a layout with one extension each');
    like(ask($app, GET => '/blog/hello')->{body}, qr/old: hello/, 'an address with a parameter');
    is(ask($app, GET => '/api/time')->{body}, '{"at":"now"}', 'an endpoint');
    my $missing = ask($app, GET => '/nothing');
    is($missing->{status}, 404, 'an address that leads nowhere');
    like($missing->{body}, qr/id="own".*nothing here/s, 'its page, in the layout');

    my $graph = $app->project->graph;
    my ($layout) = grep { $_->{name} eq 'Layout' } @{ $graph->{components} };
    is($layout->{kind}, 'layout', "Studio's graph knows the layout") or diag explain $layout;

    # An error names the file as it is, with its line
    spew("$dir/ui/pages/bad.lpl", "sub Bad() {\n    die 'in the page';\n    return <p>x</p>;\n}\n");
    $app->project->rebuild;
    my ($res, undef, $said) = quietly(sub { ask($app, GET => '/bad') });
    is($res->{status}, 500, 'an error in it');
    like($res->{body}, qr/bad\.lpl/, 'names the file');
    unlike($res->{body}, qr/bad\.lynp/, 'and no other');
    unlink "$dir/ui/pages/bad.lpl";

    # A rename changes no address and leaves nothing of the old file
    lynp('cache', $dir);
    my $cached = sub { opendir my $dh, "$dir/.lyn-cache" or die $!; return sort grep { /\.pm\z/ } readdir $dh };
    is(scalar(() = $cached->()), 7, 'a compiled file for each');
    rename "$dir/ui/components/OldCard.lynp", "$dir/ui/components/OldCard.lpl" or die $!;
    like(ask($app, GET => '/blog/hi')->{body}, qr/old: hi/, 'a renamed file, in the running app');
    like(ask(Lyn::Http::App->from_dir($dir), GET => '/blog/hi')->{body}, qr/old: hi/, 'and in a new one');
    lynp('cache', $dir);
    is(scalar(() = $cached->()), 7, 'the cache has as many files');
    is(scalar(grep { slurp("$dir/.lyn-cache/$_") =~ /OldCard\.lynp/ } $cached->()), 0, 'none of them of the old name');
};

subtest 'two files for one thing' => sub {
    my $dir = app_dir('ui/components/Card.lynp' => page(Card => 'a'), 'ui/components/Card.lpl' => page(Card => 'b'));
    like(problems($dir), qr/Card\.lynp: <Card> is also defined at \S*Card\.lpl:1/, 'a component');
    for my $case (
        [ 'the layout of the pages folder', 'ui/pages/layout.lpl', 'ui/pages/layout.lynp' ],
        [ 'the layout of shop',             'ui/pages/shop/layout.lpl', 'ui/pages/shop/layout.lynp' ],
        [ 'the page for addresses that lead nowhere', 'ui/pages/not_found.lpl', 'ui/pages/not_found.lynp' ],
        [ 'the page at /about', 'ui/pages/about.lpl', 'ui/pages/about.lynp' ],
        [ 'the page at /about', 'ui/pages/about.lynp', 'ui/pages/about/index.lynp' ],
        [ 'the page at /',      'ui/pages/index.lpl', 'ui/pages/index.lynp' ],
        [ 'the page at /users/:name', 'ui/pages/users/[id].lynp', 'ui/pages/users/[name].lynp' ],
        [ 'the page at /*rest', 'ui/pages/[...all].lynp', 'ui/pages/[...rest].lpl' ],
    ) {
        my ($what, $first, $second) = @$case;
        my $dir = app_dir($first => page(One => 1), $second => page(Two => 2));
        like(problems($dir), qr/\Q$second: \E\S*\Q$first is $what already: keep one of the two files\E/, "$what: $first and $second");
    }
    $dir = app_dir(
        'ui/pages/about.lynp' => page(About => 1), 'ui/pages/about/team.lpl' => page(Team => 1), 'ui/pages/layout.lynp' => page(Layout => 1),
        'ui/pages/about/layout.lpl' => page(AboutLayout => 1), 'ui/pages/users/[id].lynp' => page(User => 1), 'ui/pages/users/new.lpl' => page(NewUser => 1),
        'ui/pages/also.lynp' => "route('/elsewhere');\n" . page(Also => 1), 'ui/pages/also/index.lynp' => page(AlsoIndex => 1),
        'ui/other/layout.lynp' => page(OtherLayout => 1), 'ui/pages/helpers.lynp' => "sub one() { return 1; }\n", 'ui/pages/helpers.lpl' => "sub two() { return 2; }\n",
    );
    is(problems($dir), '', 'what has addresses of its own');
};

subtest 'the setting' => sub {
    for my $case ([ '{}', 'lynp' ], [ '{"extension": "lynp"}', 'lynp' ], [ '{"extension": "lpl"}', 'lpl' ], [ '{"extension": null}', 'lynp' ], [ '{"extension": ""}', 'lynp' ]) {
        my $config = Lyn::Config->load(app_dir('lyn.json' => $case->[0]));
        is($config->extension, $case->[1], $case->[0]);
        is_deeply($config->problems, [], 'which is right');
        is(Lyn::Dev::PortInfo->framework($config)->{fileExt}, ".$case->[1]", 'and what Studio shows');
    }
    is(Lyn::Dev::PortInfo->framework->{fileExt}, '.lynp', 'without a project');
    for my $wrong ('"pl"', '".lpl"', '"LPL"', '7', '["lynp"]', '"../lynp"', '"lpl\\n"', 'true') {
        my $dir = app_dir('lyn.json' => qq({"extension": $wrong, "name": "Mine"}));
        my ($config, undef, $said) = quietly(sub { Lyn::Config->load($dir) });
        is_deeply([ $config->extension, $config->name ], [ 'lynp', 'Mine' ], "$wrong: the default, and the other keys count");
        like($said, qr/\Alyn\.json: "extension" must be "lynp" or "lpl", not .+\. The default is used\.\n\z/, 'said once');
        like(problems($dir), qr/"extension" must be "lynp" or "lpl"/, 'and by check');
    }
    my $app = Lyn::Http::App->from_dir(app_dir('lyn.json' => '{"extension": "lpl"}', 'ui/pages/index.lynp' => page(Home => 'x')));
    is(studio($app, 'overview')->{framework}{fileExt}, '.lpl', "Studio's overview");
};

subtest 'generators' => sub {
    my $dir = app_dir('lyn.json' => '{"extension": "lpl"}', 'ui/pages/index.lynp' => page(Home => 'x'));
    my $made = sub ($exit, $like, @argv) {
        my ($code, $out, $err) = lynp(@argv);
        is($code, $exit, "@argv[0, 1]") or diag "$out$err";
        like($exit ? $err : $out, $like, 'and says so');
    };
    $made->(0, qr{components/DataTable\.lpl$}m, 'ui:add', 'DataTable', $dir);
    $made->(1, qr{already exists: \S*DataTable\.lpl}, 'ui:add', 'DataTable', $dir);

    # Another extension now: the file that is there is the component's
    spew("$dir/lyn.json", '{"extension": "lynp"}');
    spew("$dir/ui/components/DataTable.lpl", 'old');
    $made->(1, qr{already exists: \S*DataTable\.lpl}, 'ui:add', 'DataTable', $dir);
    is(slurp("$dir/ui/components/DataTable.lpl"), 'old', 'which is as it was');
    $made->(0, qr{DataTable\.lpl$}m, 'ui:add', 'DataTable', $dir, '--force');
    like(slurp("$dir/ui/components/DataTable.lpl"), qr/sub DataTable/, 'replaced in its place');
    is_deeply(sources($dir, 'lynp'), ['ui/pages/index.lynp'], 'no second file');
    spew("$dir/lyn.json", '{"extension": "lpl"}');

    spew("$dir/ui/components/Badge.lpl", "sub Badge() { return <i>b</i>; }\n");
    $made->(0, qr/Exported/, 'ui:export', "$dir/ui/components/Badge.lpl", "--out=$dir/b.lyn-ui.json");
    is(JSON::PP->new->utf8->decode(slurp("$dir/b.lyn-ui.json"))->{name}, 'Badge', 'its name');
    is(JSON::PP->new->utf8->decode(slurp("$dir/b.lyn-ui.json"))->{lang}, 'lynp', 'a bundle is for the language, whatever the file is called');
    $made->(1, qr/already exists: \S*Badge\.lpl/, 'ui:install', "$dir/b.lyn-ui.json", $dir);
    unlink "$dir/ui/components/Badge.lpl";
    $made->(0, qr/Badge\.lpl$/m, 'ui:install', "$dir/b.lyn-ui.json", $dir);
    $made->(1, qr/Only \.lynp and \.lpl files can be exported/, 'ui:export', "$dir/lyn.json");

    $made->(0, qr{pages/gadgets\.lpl$}m, 'make:crud', 'Gadget', $dir, '--fields=name:string');
    $made->(1, qr{already exists: \S*gadgets\.lpl}, 'make:crud', 'Gadget', $dir, '--fields=name:string');
    spew("$dir/lyn.json", '{}');
    $made->(1, qr{already exists: \S*gadgets\.lpl}, 'make:crud', 'Gadget', $dir, '--fields=name:string');
    $made->(0, qr{pages/gadgets\.lpl$}m, 'make:crud', 'Gadget', $dir, '--fields=name:string', '--force');
    is_deeply(sources($dir, 'lynp'), ['ui/pages/index.lynp'], 'never a second file');
    is(problems($dir), '', 'and all of it is right');
};

subtest 'Studio' => sub {
    my $dir = app_dir('lyn.json' => '{"extension": "lpl"}', 'ui/pages/index.lynp' => page(Home => 'x'), 'ui/components/Badge.lpl' => page(Badge => 'b'));
    my $app = Lyn::Http::App->from_dir($dir);
    is(studio($app, 'ui/add', { name => 'Pagination' })->{path}, 'ui/components/Pagination.lpl', 'a component of the kit');
    my ($pagination) = grep { $_->{name} eq 'Pagination' } @{ studio($app, 'ui/catalog')->{catalog} // [] };
    ok($pagination->{installed}, 'is there now') or diag explain $pagination;
    my $bundle = studio($app, 'ui/export', { file => 'ui/components/Badge.lpl' })->{bundle};
    is($bundle->{name}, 'Badge', 'export');
    unlink "$dir/ui/components/Badge.lpl";
    is(studio($app, 'ui/install', { bundle => JSON::PP->new->encode($bundle) })->{path}, 'ui/components/Badge.lpl', 'and install');
    my $page = studio($app, 'ui/crud', { model => 'Gadget', fields => 'name:string' });
    is($page->{path}, 'ui/pages/gadgets.lpl', 'a CRUD page') or diag explain $page;
};

subtest 'new apps' => sub {
    my $home = tempdir(CLEANUP => 1);
    for my $wrong ('pl', '.lpl', '', '../x', '1') {
        my ($exit, $out, $err) = lynp('new', "$home/wrong", "--ext=$wrong");
        is_deeply([ $exit, $out, $err ], [ 1, '', "Error: Unknown extension '$wrong': Lyn's source files end in .lynp or .lpl\n" ], "--ext=$wrong");
        ok(!-e "$home/wrong", 'nothing is written');
    }
    my ($exit, $out, $err) = lynp('new', '--ext=lpl', "$home/app");
    is($exit, 0, '--ext=lpl') or diag $err;
    is_deeply(sources("$home/app", 'lpl'), [ map { "ui/$_.lpl" } qw(components/Counter pages/index pages/layout) ], 'its files');
    is_deeply(sources("$home/app", 'lynp'), [], 'and no others');
    is(JSON::PP->new->decode(slurp("$home/app/lyn.json"))->{extension}, 'lpl', 'the key');
    is(problems("$home/app"), '', 'it is right');
    ($exit, $out) = lynp('new', "$home/app");
    is_deeply([ $exit, sources("$home/app", 'lynp') ], [ 0, [] ], 'once more with the other: the pages are there');
    like($out, qr{^Kept existing ui/pages/index\.lpl$}m, 'and named');
    lynp('new', "$home/usual");
    is(JSON::PP->new->decode(slurp("$home/usual/lyn.json"))->{extension}, 'lynp', 'without the option the key is there too');
    is(scalar @{ sources("$home/usual", 'lynp') }, 3, 'with its files');
};

subtest 'components of a repository' => sub {
    my $sha = 'a' x 40;
    local $Lyn::Ui::RemoteRegistry::FETCHER = sub ($url) {
        return { status => 200, body => $url =~ m{/commits/} ? qq({"sha":"$sha"}) : "sub Chip(\$text = '') { return <i>{\$text}</i>; }\n" };
    };
    my $dir = app_dir('lyn.json' => '{"extension": "lpl"}', 'ui/pages/index.lynp' => page(Home => 'x'));
    my $app = Lyn::Http::App->from_dir($dir);
    my $done = studio($app, 'ui/remote/install', { file => 'components/Chip.lynp', repo => 'someone/components' });
    is($done->{path}, 'ui/components/Chip.lpl', "the project's extension counts, not the repository's") or diag explain $done;
    my $target = tempdir(CLEANUP => 1);
    is(Lyn::Ui::RemoteRegistry->install('components/Chip/component/Chip.lpl', $target, repo => 'someone/components', lock_file => "$target/lock.json")->{path}, "$target/Chip.lynp", 'the other way round');
    for my $wrong ('components/Chip.pl', 'components/../Chip.lpl', 'Chip.lpl.pl') {
        ok(!eval { Lyn::Ui::RemoteRegistry->install($wrong, $target, repo => 'someone/components'); 1 }, $wrong);
        like($@, qr/Only \.lynp, \.lpl or \.lyn-ui\.json component files can be installed/, 'is none');
    }
};

subtest 'reloading' => sub {
    my $dir = app_dir('ui/pages/index.lpl' => page(Home => 'one'), 'ui/pages/notes.txt' => 'a');
    my $app  = Lyn::Http::App->from_dir($dir);
    my $code = sub { return $app->project->hmr_fingerprint->{code} };
    my $before = $code->();
    spew("$dir/ui/pages/$_", 'b') for 'notes.txt', 'index.lpl~', 'index.lpl.bak';
    is($code->(), $before, 'not a source');
    spew("$dir/ui/pages/index.lpl", page(Home => 'number two'));
    my $changed = $code->();
    isnt($changed, $before, 'a save is seen');
    like(ask($app, GET => '/')->{body}, qr/number two/, 'and the page changes');
    spew("$dir/ui/pages/more.lpl", page(More => 'x'));
    isnt($code->(), $changed, 'a new file is seen');
    is(ask($app, GET => '/more')->{status}, 200, 'and served');
};

subtest 'the editor' => sub {
    my $dir = app_dir('ui/pages/index.lynp' => "sub Home() { return <div><Tag /></div>; }\n", 'ui/components/Tag.lpl' => "sub Tag() { return <i>x</i>; }\n");
    my $at = sub ($file, $text) {
        my $path = "$dir/$file";
        my $note = Lyn::Lsp::Server->new->_diagnostics_notification("file://$path", $text);
        return $note->{params}{diagnostics};
    };
    is_deeply($at->('ui/components/Tag.lpl', "sub Tag() { return <i>x</i>; }\n"), [], 'a file that is right');
    my $wrong = $at->('ui/components/Tag.lpl', "sub Tag() {\n    return <i>x</b>;\n}\n");
    is($wrong->[0]{range}{start}{line}, 1, 'a mistake in one, on its line') or diag explain $wrong;
};

done_testing;
