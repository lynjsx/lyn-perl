use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use Cwd ();
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use File::Temp qw(tempdir);
use JSON::PP ();
use Time::HiRes ();
use LynTest::App qw(app_dir spew slurp have_sqlite quietly);

use Lyn::Cache;
use Lyn::Cli;
use Lyn::Db;
use Lyn::Queue;
use Lyn::Schedule;

# Every `lynp` command, in this process: what it prints, what it writes and how it ends
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_SPLIT_ROLE)};
$ENV{LYN_APP_SECRET} = 'commands-test-secret-0123456789abcdef';

sub lynp (@argv) {
    Lyn::Queue->reset; Lyn::Schedule->reset; Lyn::Db->reset; Lyn::Cache->reset;
    %Lyn::Project::BOOTSTRAPPED_FILES = ();
    return quietly(sub { Lyn::Cli->main(@argv) });
}
sub ran ($exit, $out_like, @argv) {
    my ($code, $out, $err) = lynp(@argv);
    my $what = 'lynp ' . join ' ', map { s{\A/.*/}{.../}r } @argv;
    is($code, $exit, "$what ends with $exit") or diag "$out\n$err";
    like($exit == 0 || $out =~ $out_like ? $out : $err, $out_like, 'and says so');
    return ($out, $err);
}

my $PAGE = "sub Home() { return <h1>Hi</h1>; }\n";

subtest 'help, version, a typo' => sub {
    ran(0, qr/\Alyn-perl v\d+\.\d+\.\d+ \(Perl v5/, $_) for qw(version --version -v);
    my ($help) = ran(0, qr/Usage:/, 'help');
    ran(0, qr/Usage:/, $_) for '--help', '-h';
    is((lynp())[1], $help, 'nothing at all is help');
    ran(1, qr/\AError: lynp has no command sevre\. It has new, serve, .*: see lynp help\n\z/, 'sevre');
    # Every command the help names is one, and the other way round
    my %named = map { $_ => 1 } $help =~ /^  lynp ([a-z]+(?::[a-z]+)?)/mg;
    my %known = map { tr/_/:/r => 1 } slurp("$RealBin/../lib/Lyn/Cli.pm") =~ /^sub _cmd_([a-z_]+) /mg;
    is_deeply([ sort keys %named ], [ sort keys %known ], 'help names them all');
    ran(0, qr/\AUsage: lynp \Q$_\E/, $_, '--help'), ran(0, qr/\AUsage: lynp \Q$_\E/, 'help', $_) for grep { $_ ne 'help' } keys %named;
    ran(1, qr/\AError: lynp has no command nope: see lynp help/, 'help', 'nope');
};

subtest 'check, list, compile, cache, clear' => sub {
    my $dir = app_dir('ui/pages/index.lynp' => <<'LYNP');
sub save($x) { return $x; }
sub Home() { my $n = state(1); return <h1 onClick={sub { $n = save(2); }}>ü {$n}</h1>; }
LYNP
    spew("$dir/ui/api/a.lynp", "route('/api/a', methods => ['GET', 'POST']);\nsub a() { return 1; }\n");
    ran(0, qr/\AOK: 2 source file\(s\)/, 'check', $dir);
    my ($json) = ran(0, qr/"ok"/, 'check', $dir, '--json');
    is(JSON::PP->new->decode($json)->{files}, 2, 'JSON');
    ran(0, qr/"ok"/, 'check', '--format', 'json', $dir);
    ran(0, qr/\A\z/, 'check', '--format', 'github', $dir);
    my ($list) = ran(0, qr{Pages \(1\):\n  / +-> <Home />\nEndpoints \(1\):\n  GET,POST +/api/a +-> a\(\)\nServer RPCs \(1\)}, 'list', $dir);
    like($list, qr/save\(\)  \S*index\.lynp:1\n +called from \S*index\.lynp/, 'and who calls them') or diag $list;
    ($json) = ran(0, qr/"rpcs"/, 'list', $dir, '--json');
    is_deeply([ map { $_->{name} } @{ JSON::PP->new->utf8->decode($json)->{rpcs} } ], ['save'], 'JSON');
    ran(0, qr/sub Home/, 'compile', "$dir/ui/pages/index.lynp");
    ran(0, qr/Home/, 'compile', '--js', "$dir/ui/pages/index.lynp");
    ran(1, qr/\AUsage: lynp compile/, 'compile');
    ran(1, qr/\AError: There is no file \S+none\.lynp$/, 'compile', "$dir/none.lynp");
    ran(0, qr/\ACached 2 compiled/, 'cache', $dir);
    ok(scalar(() = glob "$dir/.lyn-cache/*"), 'files');
    ran(0, qr/\ACleared cache/, 'clear', $dir);
    ok(!scalar(() = glob "$dir/.lyn-cache/*.pl"), 'gone');

    spew("$dir/ui/pages/b,c.lynp", "sub Broken() {\n    return <b>{\$nope}</i>;\n}\n");
    ran(1, qr/b,c\.lynp:2:\d+: error: /, 'check', $dir);
    ran(1, qr/\A::error file=\S*b%2Cc\.lynp,line=2,col=\d+::[^\n]+\n\z/, 'check', $dir, '--format', 'github');
    ran(1, qr/"line":2/, 'check', $dir, '--json');
    ran(1, qr/\AError: .*b,c\.lynp/s, 'cache', $dir);
};

subtest 'queue' => sub {
    my $dir = app_dir('ui/pages/index.lynp' => $PAGE, 'app/boot.pl' => <<'PERLX');
use v5.34; use feature 'signatures'; no warnings 'experimental::signatures';
use File::Basename qw(dirname);
Lyn::Queue->use_directory(dirname(dirname(__FILE__)) . '/jobs');
Lyn::Queue->define('greet', sub ($p, $job) { die "no name\n" unless $p->{name}; return $p->{name} }, max_attempts => 1);
if ($ENV{COMMANDS_T_DISPATCH}) { Lyn::Queue->dispatch('greet', { name => $_ }) for split /,/, $ENV{COMMANDS_T_DISPATCH}, -1 }
1;
PERLX
    { local $ENV{COMMANDS_T_DISPATCH} = 'a,,b'; ran(0, qr/\Aqueued 3  running 0  completed 0  failed 0\n\z/, 'queue:status', $dir); }
    ran(0, qr/\AProcessed 3 job\(s\)\.\n\z/, 'queue:work', '--once', $dir);
    ran(0, qr/completed 2  failed 1\n\z/, 'queue:status', $dir);
    my ($failed) = ran(0, qr/\AFailed jobs \(1\):\n  job_\w+  greet +1 attempt\(s\)  no name/, 'queue:failed', $dir);
    my ($id) = $failed =~ /(job_\w+)/;
    ran(1, qr/\AUsage: lynp queue:retry/, 'queue:retry');
    ran(1, qr/No failed job job_00/, 'queue:retry', 'job_00', $dir);
    ran(0, qr/\AQueued again: \Q$id\E\n\z/, 'queue:retry', $id, $dir);
    # A worker without --once: takes what is there and waits for more, until it is stopped
    my ($code, $out) = eval {
        local $SIG{ALRM} = sub { die "stopped\n" };
        Time::HiRes::ualarm(900_000);
        lynp('queue:work', $dir);
    };
    Time::HiRes::ualarm(0);
    ran(0, qr/queued 0 .* failed 1/, 'queue:status', $dir);
    ran(0, qr/\AQueued again: \Q$id\E\n\z/, 'queue:retry', 'all', $dir);
    ran(1, qr/No failed job all/, 'queue:retry', 'all', $dir);
};

subtest 'schedule' => sub {
    my $dir = app_dir('ui/pages/index.lynp' => $PAGE, 'app/boot.pl' => <<'PERLX');
use v5.34; use feature 'signatures'; no warnings 'experimental::signatures';
Lyn::Schedule->every_minute('tick', sub (@) { main::tick() }, without_overlapping => 1);
Lyn::Schedule->cron('never', '0 0 31 2 *', sub (@) { die 'never' });
1;
PERLX
    my $ticks = 0;
    { no warnings 'once'; *main::tick = sub { die "tick failed\n" if $ticks++ == 5; return 1 }; }
    ran(0, qr/\AScheduled tasks \(2\):\n  \* \* \* \* \* +tick +next \d{4}-\d\d-\d\d \d\d:\d\d  \(without overlapping\)\n  0 0 31 2 \* +never +next -\n\z/, 'schedule:list', $dir);
    ran(0, qr/\ARan scheduled task\(s\): tick\n\z/, 'schedule:run', $dir);
    is($ticks, 1, 'once');
    eval {
        local $SIG{ALRM} = sub { die "stopped\n" };
        Time::HiRes::ualarm(500_000);
        lynp('schedule:work', $dir);
    };
    Time::HiRes::ualarm(0);
    ok($ticks == 2 || $ticks == 3, 'schedule:work runs it, once a minute') or diag $ticks;
    unlink "$dir/app/boot.pl";
    ran(0, qr/\ANo scheduled tasks due\.\n\z/, 'schedule:run', $dir);
};

subtest 'components' => sub {
    my $dir = app_dir('ui/pages/index.lynp' => $PAGE, 'ui/components/Tag.lynp' => "sub Tag(\$t = 'x') { return <b>{\$t} é</b>; }\n");
    ran(0, qr/DataTable +v\d.*Tags: /s, 'ui:list');
    ran(1, qr/\AUsage: lynp ui:$_/, "ui:$_") for qw(add export install);
    my $made = "$dir/ui/components/DataTable.lynp";
    ran(0, qr{\AAdded UI component: \Q$made\E\n\z}, 'ui:add', 'DataTable', $dir);
    ran(1, qr/\AError: .*already exists.*--force/, 'ui:add', 'DataTable', $dir);
    ran(0, qr/\AAdded/, 'ui:add', 'DataTable', $dir, '--force');
    ran(1, qr/\AError: /, 'ui:add', $_, $dir) for 'Nope', '../DataTable', '';
    my $here = Cwd::getcwd();
    chdir $dir or die $!;
    ran(0, qr{\AExported shareable UI bundle: dist/ui/Tag\.lyn-ui\.json\n  Components: Tag\n\z}, 'ui:export', 'ui/components/Tag.lynp');
    ran(0, qr/Exported/, 'ui:export', 'ui/components/Tag.lynp', '--out=t ü.json', '--name=Tag', '--version=2.1.0', '--author=A "q"', '--description=D </script>', '--tags= a, ,b ');
    chdir $here or die $!;
    my ($file) = grep { !m{(?:dist|lyn)[^/]*\z} } glob "$dir/*.json";
    my $bundle = JSON::PP->new->utf8->decode(slurp($file));
    is_deeply([ @$bundle{qw(version author description)}, @{ $bundle->{tags} } ], [ '2.1.0', 'A "q"', 'D </script>', 'a', 'b' ], 'what the options say') or diag explain $bundle;
    ran(1, qr/\AError: /, 'ui:export', "$dir/none.lynp");
    my $other = app_dir('ui/pages/index.lynp' => $PAGE);
    ran(0, qr/\AInstalled UI component: .*Tag\.lynp\nReview installed code/, 'ui:install', $file, $other);
    is(slurp("$other/ui/components/Tag.lynp"), slurp("$dir/ui/components/Tag.lynp"), 'the same bytes');
    ran(1, qr/\AError: .*already exists/, 'ui:install', $file, $other);
    spew("$other/bad.json", '{"schema": 1}');
    ran(1, qr/\AError: /, 'ui:install', $_, $other) for "$other/bad.json", "$other/none.json";
};

subtest 'make and migrate' => sub {
    plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
    my $dir = app_dir('lyn.json' => '{"database": "database/app.sqlite"}', 'ui/pages/index.lynp' => $PAGE);
    ran(1, qr/\AUsage: lynp make:$_/, "make:$_") for qw(crud model migration);
    ran(1, qr/\AUsage: lynp make:model/, 'make:model', $_, $dir) for 'note', '../X', 'X::y', 'X;';
    ran(1, qr/\AUsage: lynp make:migration/, 'make:migration', $_, $dir) for '1x', 'a-b', "a\nb", '../x';
    my ($out) = ran(0, qr{\ACreated \Q$dir\E/app/Category\.pm\nCreated \Q$dir\E/database/migrations/\S+_create_categories\.pl\nUse it: use Category;}, 'make:model', 'Category', $dir, '--migration');
    ran(1, qr/\AError: .*exists already \(--force overwrites it\)/, 'make:model', 'Category', $dir);
    ran(0, qr/\ACreated/, 'make:model', 'Category', $dir, '--force');
    ran(0, qr{app/Shop/Box\.pm}, 'make:model', 'Shop::Box', $dir);
    like(slurp("$dir/app/Shop/Box.pm"), qr/^sub table_name   \{ 'boxes' \}/m, 'its table');
    ran(0, qr/\AMigrations \(1\):\n  pending  \S+_create_categories\n\z/, 'migrate:status', $dir);
    ran(0, qr/\AMigrated: \S+_create_categories\n\z/, 'migrate', $dir);
    ran(0, qr/\ANothing to migrate\.\n\z/, 'migrate', $dir);
    ran(0, qr/_add_due_to_categories\.pl/, 'make:migration', 'add_due_to_categories', $dir);
    ran(0, qr/_tidy\.pl/, 'make:migration', 'tidy', $dir);
    my ($tidy) = glob "$dir/database/migrations/*_tidy.pl";
    ran(1, qr/\AError: /, 'migrate', $dir);
    unlink $tidy;
    ran(0, qr/_add_due_to_categories/, 'migrate:rollback', $dir) if (lynp('migrate:status', $dir))[1] =~ /batch 2/;
    ran(0, qr/\A(?:Migrated|Nothing)/, 'migrate', $dir);
    unlink glob "$dir/database/migrations/*_create_categories.pl";
    ran(0, qr/batch 1 +\S+_create_categories  \(its file is gone\)/, 'migrate:status', $dir);
    ran(1, qr/--steps must be a number from 1/, 'migrate:rollback', $dir, "--steps=$_") for '0', '-1', 'x', '9999999';

    ($out) = ran(0, qr{Generated CRUD page: \S+/ui/pages/tasks\S*\nMigration: \S+_create_tasks\.pl\n  Route:     /tasks\n}, 'make:crud', 'Task', $dir, '--fields=title:string,done:bool,kind:enum(a|b):nullable');
    ran(1, qr/\AError: .*(?:exists|--force)/, 'make:crud', 'Task', $dir, '--fields=title');
    ran(0, qr/VirtualList.*Whoever is signed in may open the page/s, 'make:crud', 'Task', $dir, '--fields=title', '--virtual', '--auth', '--force');
    my (undef, $err) = ran(0, qr/Generated/, 'make:crud', 'Ghost', $dir);
    like($err, qr/Warning: the fields are examples \(name, status\), as the table 'ghosts' isn't there/, 'placeholders are said to be');
    spew("$dir/app/boot.pl", "die \"boot fails\\n\";\n");
    (undef, $err) = ran(0, qr/Generated/, 'make:crud', 'Later', $dir, '--fields=title');
    like($err, qr/Warning: could not run the app:\n  .*boot fails/, 'an app that does not start');
    spew("$dir/lyn.json", '{"pages": false}');
    ran(1, qr/this project has no pages folder/, 'make:crud', 'Task', $dir, '--fields=title');
};

subtest 'serve' => sub {
    # (the server itself: t/37, t/38) What `lynp serve` starts, by app.psgi or by the folder
    no warnings 'redefine';
    my @started;
    local *Lyn::Http::DevServer::run = sub ($self, %) { push @started, $self; print $self->{note} // ''; return };
    my $dir = app_dir('lyn.json' => '{"port": 8123, "host": "127.0.0.1"}', 'ui/pages/index.lynp' => $PAGE);
    ran(0, qr/\A\z/, 'serve', $dir);
    is_deeply([ @{ $started[-1] }{qw(host port)}, $started[-1]{tools} ], [ '127.0.0.1', 8123, [ 'studio', 'admin' ] ], 'as lyn.json says');
    ran(0, qr/\A\z/, 'serve', $dir, '--port', '0', '--host', '0.0.0.0');
    is_deeply([ @{ $started[-1] }{qw(host port)} ], [ '0.0.0.0', 0 ], 'or the options');
    { local $ENV{LYN_ENV} = 'production'; ran(0, qr/\A\z/, 'serve', $dir); is_deeply($started[-1]{tools}, [], 'neither in production') }
    { local $ENV{LYN_SPLIT_ROLE}; ran(0, qr/\ALyn Perl split service role: ui\n/, 'serve', $dir, '--split=ui'); is($ENV{LYN_SPLIT_ROLE}, 'ui', 'a role') }
    delete $ENV{LYN_SPLIT_ROLE};
    spew("$dir/app.psgi", 'sub { [200, [], ["mine"]] }');
    ran(0, qr/\ALyn Perl: running \S+app\.psgi\n\z/, 'serve', $dir);
    is($started[-1]{app}->({})->[2][0], 'mine', 'its own app');
    spew("$dir/app.psgi", 'use Lyn::Http::App; use File::Basename; Lyn::Http::App->from_dir(dirname(__FILE__))');
    ran(0, qr/running/, 'serve', $dir);
    isa_ok($started[-1]{app}, 'Lyn::Http::App', 'or a Lyn app');
    for my $case ([ "die \"no way\\n\"", qr/failed: no way/ ], [ '5', qr/must return a PSGI app/ ], [ 'use strict; $x = 1;', qr/failed: Global symbol/ ]) {
        spew("$dir/app.psgi", $case->[0]);
        ran(1, $case->[1], 'serve', $dir);
    }
    SKIP: {
        skip 'this user may read everything', 2 if $> == 0;
        chmod 0, "$dir/app.psgi";
        ran(1, qr/can't read \S+app\.psgi: Permission denied/, 'serve', $dir);
    }
};

done_testing;
