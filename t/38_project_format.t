use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use POSIX ();
use Test::More;
use Cwd qw(abs_path);
use Encode ();
use File::Temp qw(tempdir);
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use IO::Socket::INET;
use IPC::Open3 qw(open3);
use JSON::PP ();
use LynTest::App qw(app_dir spew slurp ask have_sqlite quietly);

use Lyn::Auth;
use Lyn::Cli;
use Lyn::Cli::NewApp;
use Lyn::Config;
use Lyn::Db;
use Lyn::Env;
use Lyn::Project;

# The layout and lyn.json that every Lyn port has (docs/project-structure.md): what `lynp new` writes, each key, the old
# names that still work, and what a wrong value does.
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
my $ROOT = abs_path("$RealBin/..");
my @KEYS = qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_SERVICE_SECRET LYN_SPLIT_ROLE LYN_DEV_SECRET_FILE);
delete @ENV{@KEYS};
$ENV{LYN_APP_SECRET} = 'project-format-test-secret-0123456789';
my $PAGE = "sub Home() { return <p>Hi</p>; }\n";

# Runs `lynp @args` in a process of its own: (exit code, what it printed, what it said on STDERR)
sub lynp (@args) {
    my %o = ref $args[-1] eq 'HASH' ? %{ pop @args } : ();
    my $base = tempdir(CLEANUP => 1);
    my $pid = fork // die $!;
    if (!$pid) {
        chdir $o{cwd} or die $! if $o{cwd};
        delete $ENV{LYN_APP_SECRET};
        $ENV{$_} = $o{env}{$_} for keys %{ $o{env} // {} };
        open STDIN,  '<', '/dev/null';
        open STDOUT, '>', "$base/out";
        open STDERR, '>', "$base/err";
        exec $^X, "-I$ROOT/lib", "$ROOT/bin/lynp", map { my $a = $_; utf8::encode($a) if utf8::is_utf8($a); $a } @args or do { require POSIX; POSIX::_exit(126) };
    }
    waitpid $pid, 0;
    return ($? >> 8, map { Encode::decode('UTF-8', slurp("$base/$_")) } qw(out err));
}

# lyn.json as text, and what was said about it
sub config ($json, %files) {
    my $dir = app_dir((defined $json ? ('lyn.json' => $json) : ()), %files);
    my $config;
    my (undef, undef, $said) = quietly(sub { $config = Lyn::Config->load($dir) });
    return ($config, Encode::decode('UTF-8', $said), $dir);
}
sub rel ($dir, @paths) { return [ map { defined $_ && index($_, "$dir/") == 0 ? substr($_, length($dir) + 1) : $_ } @paths ] }

subtest 'the standard folders, without a lyn.json' => sub {
    my ($c, $said, $dir) = config(undef);
    is($said, '', 'nothing to say');
    is_deeply(rel($dir, $c->source_dirs), ['ui'], 'sources');
    is_deeply(rel($dir, $c->pages_dir, $c->components_dir, $c->public_dir, $c->cache_dir, $c->migrations_dir), [qw(ui/pages ui/components public .lyn-cache database/migrations)], 'the others');
    is_deeply([ $c->navigation, $c->port, $c->host, $c->bootstrap, $c->database ], [ 'spa', 8080, '127.0.0.1', undef, undef ], 'and the defaults');
};

subtest 'every key' => sub {
    my ($c, $said, $dir) = config(<<'JSON', 'start/up.pl' => "1;\n");
{
    "name": "Мой \"магазин\"", "sources": ["src", "/abs/more"], "pages": "src/страницы", "components": "parts", "public": "web",
    "cache": "var/cache", "navigation": "spa", "bootstrap": "start/up.pl", "database": "data/shop.sqlite", "migrations": "data/changes",
    "port": 9001, "host": "0.0.0.0", "studio": false, "admin": false, "my_own": {"key": 1}, "$schema": "x"
}
JSON
    is($said, '', "nothing to say: keys of the app's own are its business");
    is($c->name, 'Мой "магазин"', 'name');
    is_deeply(rel($dir, $c->source_dirs), [ 'src', '/abs/more', 'parts' ], 'sources, and a folder of components outside them') or diag explain rel($dir, $c->source_dirs);
    is_deeply(rel($dir, $c->pages_dir, $c->components_dir, $c->public_dir, $c->cache_dir, $c->bootstrap, $c->database, $c->migrations_dir),
        [ Encode::encode('UTF-8', 'src/страницы'), qw(parts web var/cache start/up.pl data/shop.sqlite data/changes) ], 'folders and files');
    is_deeply([ $c->navigation, $c->port, $c->host, $c->studio, $c->admin ], [ 'spa', 9001, '0.0.0.0', 0, 0 ], 'the others');
    is((config("\xEF\xBB\xBF{\r\n  \"name\": \"A\",\r\n  \"pages\": false\r\n}\r\n"))[0]->pages_dir, undef, 'pages can be off; CRLF and a byte order mark do no harm');
    is((config('{"sources": {"ui": "App\\\\Ui"}}'))[1], '', 'sources with namespaces, as other ports write them');
    is((config('{"name": "", "port": null}'))[0]->port, 8080, 'an empty value is not set');
};

subtest 'the old names' => sub {
    for my $case (
        [ '{"title": "Shop"}', 'name', sub ($c, $dir) { $c->name }, 'Shop' ],
        [ '{"ui": "src"}', 'sources', sub ($c, $dir) { rel($dir, $c->source_dirs)->[0] }, 'src' ],
        [ '{"ui_dir": "src"}', 'sources', sub ($c, $dir) { rel($dir, $c->source_dirs)->[0] }, 'src' ],
        [ '{"public_dir": "web"}', 'public', sub ($c, $dir) { rel($dir, $c->public_dir)->[0] }, 'web' ],
        [ '{"cache_dir": "tmp"}', 'cache', sub ($c, $dir) { rel($dir, $c->cache_dir)->[0] }, 'tmp' ],
    ) {
        my ($json, $new, $read, $value) = @$case;
        my ($old) = $json =~ /"(\w+)"/;
        my ($c, $said, $dir) = config($json);
        is($read->($c, $dir), $value, "$old still works");
        is($said, "lyn.json: \"$old\" is now \"$new\"\n", 'and one line names its new name');
        my ($both, $told, $there) = config($json =~ s/\}\z/, "$new": "other"}/r =~ s/"sources": "other"/"sources": ["other"]/r);
        is($read->($both, $there), 'other', "with both, $new counts");
        is($told, "lyn.json: \"$old\" is now \"$new\", which is there too: \"$old\" isn't used\n", 'and that is said');
    }
    my ($c, $said, $dir) = config('{"navigation": "ssr"}');
    is_deeply([ $c->navigation, $said ], [ 'mpa', '' ], '"ssr", as other ports called it');

    # bootstrap.pl
    ($c, $said, $dir) = config('{}', 'bootstrap.pl' => "1;\n");
    is_deeply(rel($dir, $c->bootstrap), ['bootstrap.pl'], 'bootstrap.pl still runs');
    is($said, "bootstrap.pl is now app/boot.pl (the old place still works; \"bootstrap\": \"bootstrap.pl\" in lyn.json keeps it)\n", 'one line names the new place');
    ($c, $said, $dir) = config('{}', 'bootstrap.pl' => "1;\n", 'app/boot.pl' => "1;\n");
    is_deeply(rel($dir, $c->bootstrap), ['app/boot.pl'], 'with both, app/boot.pl runs');
    like($said, qr/\Abootstrap\.pl is not run: app\/boot\.pl is\.[^\n]*\n\z/, 'and that is said');
    ($c, $said, $dir) = config('{"bootstrap": "bootstrap.pl"}', 'bootstrap.pl' => "1;\n");
    is_deeply([ rel($dir, $c->bootstrap)->[0], $said ], [ 'bootstrap.pl', '' ], 'named in lyn.json there is nothing to say');

    # Once in a process, however often it is read
    (undef, undef, my $again) = quietly(sub { Lyn::Config->load($dir = app_dir('lyn.json' => '{"title": "A"}')); Lyn::Config->load($dir); return });
    is(scalar(() = $again =~ /\n/g), 1, 'said once');
};

subtest 'wrong values' => sub {
    for my $case (
        [ 'name', '["a"]', 'text' ], [ 'name', '5', 'text' ], [ 'pages', 'true', 'a folder, or false for none' ], [ 'pages', '{}', 'a folder, or false for none' ],
        [ 'components', '1', 'the name of a file or folder' ], [ 'public', '[]', 'the name of a file or folder' ], [ 'cache', 'false', 'the name of a file or folder' ],
        [ 'database', '{"file": "x"}', 'the name of a file or folder' ], [ 'migrations', '"a\\u0000b"', 'the name of a file or folder' ],
        [ 'navigation', '"turbo"', '"spa" or "mpa"' ], [ 'port', '"http"', 'a port number (1 to 65535)' ], [ 'port', '0', 'a port number (1 to 65535)' ],
        [ 'port', '65536', 'a port number (1 to 65535)' ], [ 'port', '80.5', 'a port number (1 to 65535)' ], [ 'dev', '"yes"', 'true or false' ], [ 'studio', '2', 'true or false' ],
        [ 'rpc_path', '"rpc"', 'a path that starts with /' ], [ 'max_body_size', '-1', 'a whole number, 0 or more' ], [ 'trusted_origins', '"x"', 'a list of texts' ], [ 'hsts', '[]', "true, false or the header's value" ],
    ) {
        my ($key, $value, $must) = @$case;
        my ($c, $said) = config("{\n" . ($key eq 'port' ? "  \"cache\": \"x\"" : '  "port": 9009') . ",\n\n  \"$key\": $value\n}");
        my $default = (config($key eq 'port' ? '{}' : '{"port": 9009}'))[0];
        like($said, qr/\Alyn\.json: "\Q$key\E" must be \Q$must\E, not [^\n]*\. The default is used\.\n\z/, "$key: $value is named, once");
        is($c->port, $default->port, 'the other keys count, and its default is used');
        is_deeply([ map { $_->{line} } @{ $c->problems } ], [4], 'and the line is known');
        is($c->fatal, undef, 'the app still starts');
    }
    my ($c, $said) = config('{"security_headers": "no", "require_service_signature": "off", "studio_remote": "yes"}');
    is_deeply([ $c->security_headers, $c->require_service_signature, $c->studio_remote ], [ 1, 1, 0 ], "a wrong value doesn't switch a protection off");
    like($said, qr/"security_headers" must be true or false, not "no"\. It stays on\./, 'says so');
    like((config('{"name": ' . JSON::PP->new->encode([ 'x' x 500 ]) . '}'))[1], qr/not \["x{58}\.\.\.\. The default/, 'a long value is cut');

    for my $case ([ '{"sources": "ui"}', 'sources' ], [ '{"sources": []}', 'sources' ], [ '{"sources": [1]}', 'sources' ], [ '{"sources": [" "]}', 'sources' ], [ '{"bootstrap": ["x"]}', 'bootstrap' ]) {
        my ($c) = config($case->[0]);
        like($c->fatal // '', qr/\Alyn\.json: "$case->[1]" must be/, "$case->[0]: the app doesn't start without its pages or its sign-in rules");
        ok(!eval { Lyn::Project->new($c)->load; 1 }, 'indeed') and next;
        like($@, qr/$case->[1]/, 'and says why');
    }
    ($c) = config('{"bootstrap": "app/missing.pl"}');
    like($c->fatal, qr/bootstrap file .*app\/missing\.pl doesn't exist/, 'nor without the bootstrap file it names');
    ok(!eval { config('{"service_secret": 5}'); 1 }, 'a wrong secret stops it');
    like($@, qr/"service_secret" must be text/, 'by name');

    for my $case ([ '{"name": "A",}', qr/isn't valid JSON \(line 1\)/ ], [ "{\n\"name\": 'A'\n}", qr/isn't valid JSON \(line 2\)/ ], [ '', qr/isn't valid JSON/ ], [ '[]', qr/must hold a JSON object/ ], [ '"x"', qr/JSON/ ], [ 'null', qr/JSON/ ], [ "{\"name\": \"\xff\"}", qr/isn't valid JSON|JSON/ ]) {
        ok(!eval { config($case->[0]); 1 }, "not an object: $case->[0]" =~ s/[^\x20-\x7e]/?/gr);
        like($@, $case->[1], 'says so') or diag $@;
        unlike($@, qr/ at \S+ line \d+\.\n\z/, 'without a line of Lyn');
    }
};

subtest '.env and production' => sub {
    my $boot = "use Lyn::Env;\nuse File::Basename qw(dirname);\nLyn::Env->load(dirname(dirname(__FILE__)) . '/.env');\n1;\n";
    my $mode = sub ($env, %set) {
        delete @ENV{@KEYS};
        Lyn::Env->reset_loaded;
        $ENV{$_} = $set{$_} for keys %set;
        my $dir = app_dir('.env' => $env, 'app/boot.pl' => $boot, 'ui/pages/index.lynp' => $PAGE);
        my $app;
        quietly(sub { $app = Lyn::Http::App->from_dir($dir) });
        my $studio = ask($app, 'GET', '/_lyn/studio')->{status};
        delete @ENV{@KEYS};
        Lyn::Env->reset_loaded;
        return $studio;
    };
    is($mode->("APP_ENV=development\n"), 200, 'development: Studio is there');
    is($mode->("APP_ENV=production\r\n"), 404, 'a .env that says production is believed (with CRLF too)');
    is($mode->("APP_ENV=development\n", PLACK_ENV => 'deployment'), 404, "but it can't say that a server isn't one");
    is($mode->("APP_ENV=development\n", APP_ENV => 'production'), 404, 'nor this');
    is($mode->("X=1\n", LYN_ENV => 'prod'), 404, 'prod is production');
};

subtest 'lynp new' => sub {
    my $home = tempdir(CLEANUP => 1);
    my ($exit, $out, $err) = lynp('new', 'мой магазин-2', { cwd => $home });
    is($exit, 0, 'makes an app') or diag $err;
    is($err, '', 'quietly');
    my $dir = "$home/" . Encode::encode('UTF-8', 'мой магазин-2');
    my @files = qw(.env .gitignore app.psgi app/boot.pl database/migrations/DAY_000000_create_users.pl lyn.json public/style.css ui/components/Counter.lynp ui/pages/index.lynp ui/pages/layout.lynp ui/pages/dashboard.lynp ui/pages/login.lynp ui/pages/register.lynp);
    s/DAY/POSIX::strftime('%Y_%m_%d', gmtime)/e for @files;
    is_deeply([ sort grep { length } map { s{\A\Q$dir\E/}{}r } split /\n/, qx(find "$dir" -type f) ], [ sort @files ], 'the standard layout');
    is_deeply(JSON::PP->new->decode(slurp("$dir/lyn.json") =~ s/(.*)/Encode::decode('UTF-8', $1)/sre), {
        name => 'Мой Магазин 2', pages => 'ui/pages', login_path => '/login', components => 'ui/components', extension => 'lynp', public => 'public', cache => '.lyn-cache', navigation => 'spa',
        bootstrap => 'app/boot.pl', database => 'database/app.sqlite', migrations => 'database/migrations', port => 8080,
    }, 'the standard keys, named after its folder');
    like($out, qr{^Next steps:\n  cd 'мой магазин-2'\n  (\S+) migrate\n  \1 serve\n  Open http://127\.0\.0\.1:8080\n}m, 'and how to start it');
    is((stat "$dir/.env")[2] & 0777, 0600, "its key is for this user's eyes");
    my ($key) = slurp("$dir/.env") =~ /^(?:LYN_APP_SECRET|APP_KEY)=(\S+)$/m;
    like($key, qr/\A[0-9a-f]{64}\z/, 'a key of its own');
    like(slurp("$dir/.gitignore"), qr/^\/?\.env$/m, 'that git leaves out');
    like(slurp("$dir/.gitignore"), qr/^\/?\.lyn-cache\/?$/m, 'and the cache');

    ($exit, $out, $err) = lynp('check', $dir);
    is_deeply([ $exit, $err ], [ 0, '' ], 'it is right') or diag $out;
    ($exit, $out) = lynp('list', $dir);
    like($out, qr{/\s+-> <\w+ />}, 'with a page');
    is((lynp('check', $dir, { env => { PLACK_ENV => 'deployment' } }))[0], 0, 'also as a server runs it');

    # A second time, and into a folder with files: refused, and nothing is written
    spew("$dir/ui/pages/index.lynp", $PAGE);
    ($exit, undef, $err) = lynp('new', $dir);
    is($exit, 1, 'not again');
    like($err, qr/holds files already \(\.env\): lynp new needs a new or empty folder$/m, 'with the reason');
    is(slurp("$dir/ui/pages/index.lynp"), $PAGE, 'what is there stays');
    spew("$home/notes/readme.txt", 'mine');
    is((lynp('new', "$home/notes"))[0], 1, 'nor beside other files');
    ok(!-e "$home/notes/lyn.json", 'nothing is written');
    spew("$home/cloned/.git/HEAD", 'x');
    is((lynp('new', "$home/cloned"))[0], 0, 'a new repository is an empty folder');

    is_deeply([ (lynp('new'))[ 0, 2 ] ], [ 1, "Usage: lynp new <folder>   (lynp new my-app)\n" ], 'without a name');
    is((lynp('new', '--name'))[0], 1, 'an option is no name');
    spew("$home/file", 'x');
    is_deeply([ (lynp('new', "$home/file"))[ 0, 2 ] ], [ 1, "Error: '$home/file' is a file, not a folder\n" ], 'a file in the way');
    is_deeply([ (lynp('new', "$home/file/app"))[0] ], [1], 'also further up');
    SKIP: {
        skip 'this user may write everywhere', 2 if $> == 0;
        mkdir "$home/locked" or die $!;
        chmod 0555, "$home/locked";
        ($exit, undef, $err) = lynp('new', "$home/locked/app");
        is($exit, 1, 'a folder it may not write to');
        like($err, qr/\AError: Can't make the folder .*locked.*Permission denied\n\z/, 'in one line');
        chmod 0755, "$home/locked";
    }
    # Names
    is(Lyn::Cli::NewApp->app_name("/x/$_->[0]"), $_->[1], "$_->[0] is $_->[1]") for [ 'my-shop', 'My Shop' ], [ 'my_app.v2', 'My App V2' ], [ '---', 'Lyn App' ], [ 'a"b\'<c>$x', 'A B C X' ];
};

subtest 'the new app runs' => sub {
    plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
    my $dir = tempdir(CLEANUP => 1) . '/shop';
    is((lynp('new', $dir))[0], 0, 'made');
    is((lynp('make:model', 'Product', $dir, '--migration'))[0], 0, 'a model');
    ok(-f "$dir/app/Product.pm", 'goes to app/');
    is((lynp('migrate', $dir))[0], 0, 'its table');
    ok(-f "$dir/database/app.sqlite", 'in the database lyn.json names');
    is((lynp('make:crud', 'Item', $dir, '--fields=title:string,price:float'))[0], 0, 'a page for a table');
    my ($exit, $out) = lynp('check', $dir);
    is($exit, 0, 'all of it is right') or diag $out;

    # `lynp serve`: on its port, and with a port somebody has
    my $taken = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1) or die $!;
    my $port = $taken->sockport;
    my ($code, undef, $err) = lynp('serve', $dir, "--port=$port");
    is($code, 1, 'a port in use');
    like($err, qr/\AError: Port $port is already in use on 127\.0\.0\.1, perhaps by another `lynp serve`\. Stop that program, or choose another port: --port \d+\n\z/, 'is named, with another to choose') or diag $err;
    is((lynp('serve', $dir, '--port', $_))[0], 1, "no port: $_") for 'http', '70000', '-1', '';
    is_deeply([ (lynp('serve', "$dir/none"))[ 0, 2 ] ], [ 1, "Error: There is no folder $dir/none\n" ], 'no folder');
    spew("$dir/lyn.json", '{"sources": 5}');
    ($code, undef, $err) = lynp('serve', $dir, '--port=0');
    is($code, 1, "an app that can't start says so and ends");
    like($err, qr/"sources" must be a list of folders/, 'by name');
};

subtest 'the commands follow lyn.json' => sub {
    my $dir = app_dir('lyn.json' => '{"sources": ["src"], "pages": "src/views", "components": "src/parts", "migrations": "db/changes", "cache": "var/compiled"}', 'src/views/index.lynp' => $PAGE, 'src/parts/Box.lynp' => "sub Box() { return <b>x</b>; }\n");
    is((lynp('ui:add', 'DataTable', $dir))[0], 0, 'a component of the kit');
    ok(-f "$dir/src/parts/DataTable.lynp", 'goes to its components folder');
    is((lynp('make:migration', 'create_things', $dir))[0], 0, 'a migration');
    is(scalar(() = glob "$dir/db/changes/*_create_things.pl"), 1, 'to its migrations folder');
    is((lynp('cache', $dir))[0], 0, 'the cache');
    ok(-d "$dir/var/compiled", 'to its cache folder');
    is((lynp('clear', $dir))[0], 0, 'cleared');
    my ($exit, undef, $err) = lynp('migrate', $dir);
    is($exit, 1, 'migrate without a database');
    like($err, qr/no database: set "database" in lyn\.json/, 'says what to set');
    spew("$dir/lyn.json", '{"port": "x"}');
    ($exit, my $out, $err) = lynp('check', $dir);
    is($exit, 1, 'a wrong key fails lynp check');
    like($out, qr/lyn\.json:1:\d+: error: .*"port" must be a port number/, 'at its line') or diag $out;
    ($exit, undef, $err) = lynp('cache', $dir);
    is($exit, 1, 'and lynp cache');
    spew("$dir/lyn.json", '{"port": }');
    for my $cmd (qw(serve check list cache clear migrate make:crud)) {
        ($exit, undef, $err) = lynp($cmd, $cmd eq 'make:crud' ? ('X', $dir) : $dir);
        is($exit, 1, "$cmd with a broken lyn.json");
        like($err, qr/\AError: \S*lyn\.json isn't valid JSON \(line 1\): [^\n]*\n\z/, 'says so in one line') or diag $err;
    }
};

subtest 'odd places' => sub {
    # Spaces, letters of other alphabets, symlinks
    my $base = tempdir(CLEANUP => 1);
    my $dir = "$base/" . Encode::encode('UTF-8', 'a b/ü \'q\'');
    spew("$dir/lyn.json", '{"name": "A"}');
    spew("$dir/ui/pages/index.lynp", $PAGE);
    is((lynp('check', $dir))[0], 0, 'a folder with spaces, quotes and ü');
    symlink $dir, "$base/link" or die $!;
    is((lynp('check', "$base/link"))[0], 0, 'by a link');
    is((lynp('check', '.', { cwd => $dir }))[0], 0, 'as .');
    is((lynp('check', "$dir/../" . Encode::encode('UTF-8', 'ü \'q\'')))[0], 0, 'with ..');
    SKIP: {
        skip 'this user may write everywhere', 2 if $> == 0;
        chmod 0555, $dir;
        my $app = Lyn::Http::App->from_dir($dir, dev => 1);
        is(ask($app, 'GET', '/')->{status}, 200, 'a folder nobody may write to still serves its pages');
        my ($exit, undef, $err) = lynp('cache', $dir);
        ok($exit == 1 && $err =~ /\A(?:Error: )?[^\n]*(?:Permission denied|cannot|can't)[^\n]*\n\z/i, 'and lynp cache says in one line that it can not') or diag "$exit $err";
        chmod 0755, $dir;
    }
};

done_testing;
