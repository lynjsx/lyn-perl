package Lyn::Cli;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Spec;
use File::Path qw(make_path);
use File::Basename qw(basename);
use Scalar::Util ();
use JSON::PP qw(encode_json);

use Lyn;
use Lyn::Config;
use Lyn::Project;
use Lyn::Http::App;
use Lyn::Http::DevServer;
use Lyn::Compiler::FileCompiler;
use Lyn::Lsp::Server;
use Lyn::Ui::UiKit;
use Lyn::Ui::Scaffold;
use POSIX ();

sub run ($class, @argv) {
    my $cmd = shift @argv // 'help';

    return $class->_cmd_version()       if $cmd eq 'version' || $cmd eq '--version' || $cmd eq '-v';
    return $class->_cmd_help()          if $cmd eq 'help'    || $cmd eq '--help'    || $cmd eq '-h';
    return $class->_cmd_new(@argv)      if $cmd eq 'new';
    return $class->_cmd_serve(@argv)    if $cmd eq 'serve';
    return $class->_cmd_check(@argv)    if $cmd eq 'check';
    return $class->_cmd_list(@argv)     if $cmd eq 'list';
    return $class->_cmd_compile(@argv)  if $cmd eq 'compile';
    return $class->_cmd_cache(@argv)        if $cmd eq 'cache';
    return $class->_cmd_clear(@argv)        if $cmd eq 'clear';
    return $class->_cmd_queue_work(@argv)   if $cmd eq 'queue:work';
    return $class->_cmd_schedule_run(@argv) if $cmd eq 'schedule:run';
    return $class->_cmd_schedule_work(@argv) if $cmd eq 'schedule:work';
    return $class->_cmd_schedule_list(@argv) if $cmd eq 'schedule:list';
    return $class->_cmd_queue_status(@argv)  if $cmd eq 'queue:status';
    return $class->_cmd_queue_failed(@argv)  if $cmd eq 'queue:failed';
    return $class->_cmd_queue_retry(@argv)   if $cmd eq 'queue:retry';
    return $class->_cmd_lsp(@argv)          if $cmd eq 'lsp';
    return $class->_ui(\&_cmd_ui_list, @argv)    if $cmd eq 'ui:list';
    return $class->_ui(\&_cmd_ui_add, @argv)     if $cmd eq 'ui:add';
    return $class->_ui(\&_cmd_ui_export, @argv)  if $cmd eq 'ui:export';
    return $class->_ui(\&_cmd_ui_install, @argv) if $cmd eq 'ui:install';
    return $class->_ui(\&_cmd_make_crud, @argv)  if $cmd eq 'make:crud';
    return $class->_ui(\&_cmd_make_model, @argv)       if $cmd eq 'make:model';
    return $class->_ui(\&_cmd_make_migration, @argv)   if $cmd eq 'make:migration';
    return $class->_ui(\&_cmd_migrate, @argv)          if $cmd eq 'migrate';
    return $class->_ui(\&_cmd_migrate_status, @argv)   if $cmd eq 'migrate:status';
    return $class->_ui(\&_cmd_migrate_rollback, @argv) if $cmd eq 'migrate:rollback';

    warn "Unknown lynp command: $cmd\n";
    $class->_cmd_help();
    return 1;
}

sub _cmd_version ($class) {
    print "lyn-perl v" . Lyn->version . " (Perl $^V)\n";
    return 0;
}

sub _cmd_help ($class) {
    print <<'HELP';
lynp — Lyn Perl (.lynp) CLI

Usage:
  lynp new <dir>                         Scaffold a new zero-dep Lyn Perl app
  lynp serve [dir] [--port N] [--host H] [--split=api|ui]  Start DevServer + Lyn Studio + Lyn Admin
  lynp serve [dir] --reuse                                 The same; exits with 0 when this project's dev server already has the port
  lynp check [dir] [--format text|json|github]             Compile & check all .lynp files
  lynp list  [dir] [--json]                                List pages, JSON endpoints, and RPCs
  lynp compile <file.lynp> [--js]                          Inspect compiled Perl or JS output
  lynp cache [dir] / clear [dir]                           Pre-compile or clear .lyn-cache/
  lynp queue:work [dir] [--once]                           Process durable background jobs
  lynp queue:status [dir]                                  Count jobs by status
  lynp queue:failed [dir]                                  List failed jobs with their errors
  lynp queue:retry <id|all> [dir]                          Queue failed job(s) again
  lynp schedule:run [dir]                                  Execute due cron scheduled tasks
  lynp schedule:work [dir]                                 Run due tasks every minute, without system cron
  lynp schedule:list [dir]                                 List scheduled tasks and their next run
  lynp lsp                                                 Start built-in stdio LSP 3.17 server
  lynp ui:list                                             List the built-in shareable UI components
  lynp ui:add <Component> [dir] [--force]                  Copy a built-in component into ui/components/
  lynp ui:export <file.lynp> [--out=F] [--name=N] [--version=V] [--author=A] [--description=D] [--tags=a,b]
                                                           Package a component as a shareable .lyn-ui.json bundle
  lynp ui:install <bundle.lyn-ui.json> [dir] [--force]     Install a shared bundle into ui/components/
  lynp make:crud <Model> [dir] [--fields=title:string,price:float,notes:text:nullable] [--virtual] [--auth] [--force]
                                                           Generate a database-backed CRUD page in ui/pages/
  lynp make:model <Model> [dir] [--migration]              Create lib/<Model>.pm (and the migration of its table)
  lynp make:migration <name> [dir]                         Create database/migrations/<time>_<name>.pl
  lynp migrate [dir]                                       Run the migrations not run yet
  lynp migrate:status [dir]                                List the migrations and whether they ran
  lynp migrate:rollback [dir] [--steps=N]                  Undo the last batch (or the last N)
  lynp version                           Print version
HELP
    return 0;
}

sub _cmd_new ($class, @argv) {
    my $target = shift @argv;
    unless (defined $target && length($target)) {
        warn "Usage: lynp new <directory>\n";
        return 1;
    }
    my $root = File::Spec->rel2abs($target);
    make_path(
        File::Spec->catdir($root, 'ui', 'pages'),
        File::Spec->catdir($root, 'public'),
    );

    _write_new(File::Spec->catfile($root, 'lyn.json'), encode_json({
        title      => 'My Lyn Perl App',
        navigation => 'spa',
        dev        => JSON::PP::true,
        studio     => JSON::PP::true,
    }) . "\n");

    _write_new(File::Spec->catfile($root, 'app.psgi'), <<'PSGI');
# The app: `lynp serve` runs this file, as plackup, Starman or any PSGI server does. Middleware goes here.
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use Lyn::Http::App;

my $app = Lyn::Http::App->from_dir(dirname(abs_path(__FILE__)));

# $app->use(Lyn::Auth->session_middleware(...));
# $app->use(sub ($req, $next) { my $res = $next->($req); $res->set_header('X-Frame-Options', 'DENY'); $res });

$app->to_psgi;
PSGI

    _write_new(File::Spec->catfile($root, 'public', 'style.css'), <<'CSS');
body { font-family: system-ui, sans-serif; margin: 0; background: #0f172a; color: #e2e8f0; }
main { max-width: 720px; margin: 48px auto; padding: 0 20px; }
.card { background: #1e293b; border: 1px solid #334155; border-radius: 10px; padding: 20px; }
button { background: #6366f1; color: #fff; border: 0; border-radius: 6px; padding: 8px 14px; cursor: pointer; font-weight: 600; }
a { color: #93c5fd; }
CSS

    _write_new(File::Spec->catfile($root, 'ui', 'pages', 'layout.lynp'), <<'LAYOUT');
sub Layout($children = '') {
    return (
        <html lang="en">
        <head>
            <meta charset="utf-8" />
            <meta name="viewport" content="width=device-width, initial-scale=1" />
            <title>My Lyn Perl App</title>
            <link rel="stylesheet" href="/style.css" />
        </head>
        <body>
            <main>{$children}</main>
        </body>
        </html>
    );
}
LAYOUT

    _write_new(File::Spec->catfile($root, 'ui', 'pages', 'index.lynp'), <<'INDEX');
sub double_on_server($n) {
    return $n * 2;
}

sub Home() {
    my $count = state(1);
    Page->title("Lyn Perl — Count $count");

    return (
        <section class="card">
            <h1>Hello from Lyn Perl (.lynp)</h1>
            <p>Count: <strong>{$count}</strong></p>
            <button onClick={sub { $count++; }}>+1 (Client)</button>
            {" "}
            <button onClick={sub { $count = double_on_server($count); }}>x2 (Perl RPC)</button>
            <p><a href="/_lyn/studio" data-reload>Open Lyn Studio &rarr;</a></p>
        </section>
    );
}
INDEX

    _write_vscode($root);

    print "Created Lyn Perl app in $root\n";
    print "Run: lynp serve $target\n";
    return 0;
}

# How VS Code starts the dev server and stops at breakpoints in .lynp files (docs/cli.md, "Debug in VS Code")
sub _write_vscode ($root) {
    my $dir = File::Spec->catdir($root, '.vscode');
    make_path($dir);
    my $n = 0;
    my %rank = map { $_ => ++$n } qw(version name label type request program command configurations);    # (what one looks for first)
    my $json = JSON::PP->new->utf8->pretty->indent_length(2)->space_before(0)
        ->sort_by(sub { ($rank{$JSON::PP::a} // 99) <=> ($rank{$JSON::PP::b} // 99) || $JSON::PP::a cmp $JSON::PP::b });
    my %browser = (type => 'chrome', request => 'launch', webRoot => '${workspaceFolder}', skipFiles => ['**/_lyn/**']);
    _write_new(File::Spec->catfile($dir, 'launch.json'), $json->encode({
        version        => '0.2.0',
        configurations => [
            { name => 'Lyn: browser only', %browser, url => 'http://127.0.0.1:8083', preLaunchTask => 'lynp serve' },
            {
                name => 'Lyn: server only', type => 'perl', request => 'launch', program => '${workspaceFolder}/.vscode/serve.pl',
                root => '${workspaceFolder}', args => [ '--port', '8090' ], exec => 'perl', execArgs => [], env => {}, inc => [],
                console => 'integratedTerminal', sessions => 'single', stopOnEntry => JSON::PP::false,
            },
            {
                name => 'Lyn: browser at 8090', %browser, url => 'http://127.0.0.1:8090', preLaunchTask => 'wait for port 8090',
                presentation => { hidden => JSON::PP::true },
            },
        ],
        compounds => [ {
            name => 'Lyn: full stack (server + browser)', configurations => [ 'Lyn: server only', 'Lyn: browser at 8090' ],
            stopAll => JSON::PP::true,
        } ],
    }));
    _write_new(File::Spec->catfile($dir, 'tasks.json'), $json->encode({
        version => '2.0.0',
        tasks   => [
            {
                label => 'lynp serve', type => 'shell', command => 'lynp serve --reuse', options => { cwd => '${workspaceFolder}' },
                isBackground => JSON::PP::true,
                problemMatcher => {
                    owner      => 'lyn',
                    pattern    => { regexp => '^(__lyn_none__)(\\d+)(.*)$', file => 1, line => 2, message => 3 },
                    background => {
                        activeOnStart => JSON::PP::true, beginsPattern => '^__lyn_none__$',
                        endsPattern   => 'dev server (listening|already listening) on http',
                    },
                },
            },
            {
                label => 'wait for port 8090', type => 'process', command => 'perl',
                args  => [ '-MIO::Socket::INET', '-e',
                    q{for (1 .. 150) { exit if IO::Socket::INET->new('127.0.0.1:8090'); select(undef, undef, undef, 0.2) } die "nothing answers on port 8090\n"} ],
                presentation => { reveal => 'silent' }, problemMatcher => [],
            },
        ],
    }));
    _write_new(File::Spec->catfile($dir, 'settings.json'), $json->encode({ 'debug.allowBreakpointsEverywhere' => JSON::PP::true }));
    _write_new(File::Spec->catfile($dir, 'serve.pl'), <<'SERVE');
# `lynp serve` under Perl's debugger: what "Lyn: server only" in launch.json runs.
use v5.34;
use Lyn::Cli;

# The app is compiled before the program starts, so that breakpoints in its .lynp files can be set at the start
my $serve;
BEGIN { $serve = Lyn::Cli->prepare_serve(@ARGV) }
exit $serve->();
SERVE
    return;
}

sub _cmd_serve ($class, @argv) { return $class->prepare_serve(@argv)->() }

# Loads the app, and returns the sub that serves it and returns the exit status
sub prepare_serve ($class, @argv) {
    my ($dir, $port, $host, $split, $reuse) = ('.', undef, undef, undef, 0);
    while (@argv) {
        my $a = shift @argv;
        if ($a eq '--port' || $a eq '-p')    { $port  = shift @argv; }
        elsif ($a eq '--host' || $a eq '-h') { $host  = shift @argv; }
        elsif ($a =~ /\A--(?:split|only)=(.+)\z/) { $split = $1; }
        elsif ($a eq '--split' || $a eq '--only') { $split = shift @argv; }
        elsif ($a eq '--reuse')              { $reuse = 1; }
        else                                 { $dir   = $a; }
    }
    # Before the app's own code runs: a server that says it runs has to have the port
    my $given = Lyn::Config->load($dir);
    my ($at, $on) = ($host // $given->host, defined($port) ? int($port) : $given->port);
    if (Lyn::Http::DevServer->taken($at, $on)) {
        if ($reuse && Lyn::Http::DevServer->serves($at, $on, $given)) {
            print "Lyn Perl dev server already listening on http://$at:$on: it is this project's\n";
            return sub { 0 };
        }
        warn "$at:$on is already in use by another " . ($reuse ? 'server' : 'program') . ": stop it, or choose another port with --port\n";
        return sub { 1 };
    }
    # Before the app is built: an `api` node reads its role to require signed calls (and a secret in production)
    if (defined $split) {
        $ENV{LYN_SPLIT_ROLE} = $split;
        print "Lyn Perl split service role: $split\n";
    }
    # The app's own app.psgi when it has one (its middleware, sessions...), otherwise the app as from_dir builds it
    my ($app, $config) = _serve_app($dir);
    my $srv = Lyn::Http::DevServer->new(
        app  => $app,
        host => $host // $config->host,
        port => defined($port) ? int($port) : $config->port,
    );
    return sub {
        if (!eval { $srv->listen; 1 }) {
            warn $@ =~ s/ at \S+ line \d+\.?\n\z//r . ": choose another port with --port\n";
            return 1;
        }
        $srv->run;
        return 0;
    };
}

# (app, config) for `lynp serve`: app.psgi's answer (a PSGI app or a Lyn::Http::App) when the directory has one
sub _serve_app ($dir) {
    my $psgi = File::Spec->rel2abs(File::Spec->catfile($dir, 'app.psgi'));
    unless (-f $psgi) {
        my $app = Lyn::Http::App->from_dir($dir);
        return ($app, $app->config);
    }
    print "Lyn Perl: running $psgi\n";
    my $app = do {
        package main;
        local $0 = $psgi;
        my $res = do $psgi;
        die "lynp serve: $psgi failed: $@" if $@;
        die "lynp serve: can't read $psgi: $!" if !defined($res) && $!;
        $res;
    };
    if (ref($app) eq 'CODE') {
        return ($app, Lyn::Config->load($dir));
    }
    if (Scalar::Util::blessed($app) && $app->isa('Lyn::Http::App')) {
        return ($app, $app->config);
    }
    die "lynp serve: $psgi must return a PSGI app (Lyn::Http::App->from_dir(...)->to_psgi) or a Lyn::Http::App\n";
}

sub _cmd_queue_work ($class, @argv) {
    my ($dir, $once) = ('.', 0);
    while (@argv) {
        my $a = shift @argv;
        if ($a eq '--once') { $once = 1; }
        else                { $dir = $a; }
    }
    Lyn::Project->new(Lyn::Config->load($dir))->load;
    if ($once) {
        my $ran = Lyn::Queue->work_all;
        print 'Processed ' . scalar(@$ran) . " job(s).\n";
        return 0;
    }
    print "Lyn Perl queue worker started (Ctrl+C to stop)...\n";
    while (1) {
        my $j = Lyn::Queue->work_next;
        select(undef, undef, undef, $j ? 0.05 : 0.5);
    }
}

sub _cmd_schedule_work ($class, @argv) {
    my $dir = shift @argv // '.';
    Lyn::Project->new(Lyn::Config->load($dir))->load;
    print "Lyn Perl scheduler started (Ctrl+C to stop)...\n";
    my $last = 0;
    while (1) {
        my $minute = int(time() / 60) * 60;
        if ($minute > $last) {
            $last = $minute;
            my $ran = eval { Lyn::Schedule->run_due($minute) };
            if (!$ran) { warn "schedule: $@"; }
            elsif (@$ran) { print scalar(localtime($minute)) . ': ' . join(', ', @$ran) . "\n"; }
        }
        sleep(1);
    }
}

sub _cmd_schedule_list ($class, @argv) {
    my $dir = shift @argv // '.';
    Lyn::Project->new(Lyn::Config->load($dir))->load;
    my $tasks = Lyn::Schedule->tasks;
    print "Scheduled tasks (" . scalar(@$tasks) . "):\n";
    for my $t (@$tasks) {
        my $next = Lyn::Schedule->next_run($t->{expression});
        printf "  %-14s %-24s next %s%s\n", $t->{expression}, $t->{name},
            defined($next) ? POSIX::strftime('%Y-%m-%d %H:%M', localtime($next)) : '-',
            $t->{without_overlapping} ? '  (without overlapping)' : '';
    }
    return 0;
}

sub _cmd_queue_status ($class, @argv) {
    my $dir = shift @argv // '.';
    Lyn::Project->new(Lyn::Config->load($dir))->load;
    Lyn::Queue->manager->_load_persisted if defined Lyn::Queue->manager->{storage_dir};
    my $s = Lyn::Queue->stats;
    printf "queued %d  running %d  completed %d  failed %d\n", @$s{qw(queued running completed failed)};
    return 0;
}

sub _cmd_queue_failed ($class, @argv) {
    my $dir = shift @argv // '.';
    Lyn::Project->new(Lyn::Config->load($dir))->load;
    Lyn::Queue->manager->_load_persisted if defined Lyn::Queue->manager->{storage_dir};
    my $failed = [ sort { ($a->{created_at} // 0) <=> ($b->{created_at} // 0) } @{ Lyn::Queue->failed_jobs } ];
    print "Failed jobs (" . scalar(@$failed) . "):\n";
    printf "  %s  %-16s %d attempt(s)  %s\n", $_->{id}, $_->{name}, $_->{attempts}, $_->{error} // '' for @$failed;
    return 0;
}

sub _cmd_queue_retry ($class, @argv) {
    my $id = shift @argv;
    unless (defined $id) {
        warn "Usage: lynp queue:retry <id|all> [dir]\n";
        return 1;
    }
    my $dir = shift @argv // '.';
    Lyn::Project->new(Lyn::Config->load($dir))->load;
    my $done = Lyn::Queue->retry($id);
    print @$done ? 'Queued again: ' . join(', ', @$done) . "\n" : "No failed job $id.\n";
    return @$done ? 0 : 1;
}

sub _cmd_schedule_run ($class, @argv) {
    my $dir = shift @argv // '.';
    Lyn::Project->new(Lyn::Config->load($dir))->load;
    my $ran = Lyn::Schedule->run_due;
    print @$ran ? 'Ran scheduled task(s): ' . join(', ', @$ran) . "\n" : "No scheduled tasks due.\n";
    return 0;
}

sub _cmd_check ($class, @argv) {
    my ($dir, $format) = ('.', 'text');
    while (@argv) {
        my $a = shift @argv;
        if ($a eq '--format' || $a eq '-f') { $format = shift @argv; }
        elsif ($a eq '--json')              { $format = 'json'; }
        else                                { $dir = $a; }
    }
    my $proj = Lyn::Project->new(Lyn::Config->load($dir));
    my $res  = $proj->check_all;

    if ($format eq 'json') {
        print encode_json($res) . "\n";
    } elsif ($format eq 'github') {
        for my $d (@{ $res->{diagnostics} }) {
            # A file name or message must not start a workflow command of its own
            my ($file, $msg) = map { s/([%\r\n])/sprintf '%%%02X', ord $1/ger } $d->{file}, $d->{message};
            $file =~ s/([:,])/sprintf '%%%02X', ord $1/ge;
            print "::error file=$file,line=$d->{line},col=$d->{col}::$msg\n";
        }
    } else {
        if ($res->{ok}) {
            print "OK: $res->{files} .lynp file(s) compiled cleanly (0 errors).\n";
        } else {
            for my $d (@{ $res->{diagnostics} }) {
                print "$d->{file}:$d->{line}:$d->{col}: error: $d->{message}\n";
            }
        }
    }
    return $res->{ok} ? 0 : 1;
}

sub _cmd_list ($class, @argv) {
    my ($dir, $as_json) = ('.', 0);
    while (@argv) {
        my $a = shift @argv;
        if ($a eq '--json') { $as_json = 1; }
        else                { $dir = $a; }
    }
    my $proj = Lyn::Project->new(Lyn::Config->load($dir))->load;
    my $data = {
        pages     => [ map { { pattern => $_->{pattern}, component => $_->{comp}, file => $_->{file} } } @{ $proj->page_routes } ],
        endpoints => [ map { { methods => $_->{methods}, pattern => $_->{pattern}, fn => $_->{name} } } @{ $proj->endpoints } ],
        rpcs      => [ map { { name => $_->{name}, file => $_->{file}, line => $_->{line}, callers => $_->{callers} } }
            @{ $proj->server_registry->callable } ],
    };
    if ($as_json) {
        print encode_json($data) . "\n";
        return 0;
    }
    print "Pages (" . scalar(@{ $data->{pages} }) . "):\n";
    printf "  %-24s -> <%s />\n", $_->{pattern}, $_->{component} for @{ $data->{pages} };
    print "Endpoints (" . scalar(@{ $data->{endpoints} }) . "):\n";
    printf "  %-10s %-20s -> %s()\n", join(',', @{ $_->{methods} }), $_->{pattern}, $_->{fn} for @{ $data->{endpoints} };
    print "Server RPCs (" . scalar(@{ $data->{rpcs} }) . ") - reachable from the browser by anyone who can load your pages:\n";
    for my $r (@{ $data->{rpcs} }) {
        printf "  %s()  %s:%d\n", $r->{name}, $r->{file}, $r->{line};
        printf "      called from %s\n", $_ for @{ $r->{callers} };
    }
    return 0;
}

sub _cmd_compile ($class, @argv) {
    my ($file, $show_js) = (undef, 0);
    while (@argv) {
        my $a = shift @argv;
        if ($a eq '--js') { $show_js = 1; }
        else              { $file = $a; }
    }
    unless (defined $file && -f $file) {
        warn "Usage: lynp compile <file.lynp> [--js]\n";
        return 1;
    }
    my $c = Lyn::Compiler::FileCompiler->compile_file($file);
    binmode(STDOUT, ':encoding(UTF-8)');
    if ($show_js) {
        print $c->{js_browser_fn};
        print $c->{js_components}{$_} for sort keys %{ $c->{js_components} };
    } else {
        print $c->{perl_code};
    }
    return 0;
}

sub _cmd_cache ($class, @argv) {
    my $dir  = shift @argv // '.';
    my $proj = Lyn::Project->new(Lyn::Config->load($dir))->load;
    my $n    = $proj->write_cache;
    print "Cached $n compiled .lynp file(s) into " . $proj->config->cache_dir . "\n";
    return 0;
}

sub _cmd_clear ($class, @argv) {
    my $dir  = shift @argv // '.';
    my $proj = Lyn::Project->new(Lyn::Config->load($dir));
    $proj->clear_cache;
    print "Cleared cache at " . $proj->config->cache_dir . "\n";
    return 0;
}

sub _cmd_lsp ($class, @argv) {
    Lyn::Lsp::Server->new->run;
    return 0;
}

# UI kit commands report problems as one line on STDERR and exit 1
sub _ui ($class, $cmd, @argv) {
    my $rc = eval { $cmd->($class, @argv) };
    return $rc if defined $rc;
    my $err = "$@";
    $err =~ s/\s+\z//;
    warn "Error: $err\n";
    return 1;
}

sub _parse_flags (@argv) {
    my (@pos, %flags);
    for my $a (@argv) {
        if ($a =~ /\A--([A-Za-z][\w-]*)=(.*)\z/s) { $flags{$1} = $2; }
        elsif ($a =~ /\A--([A-Za-z][\w-]*)\z/)   { $flags{$1} = 1; }
        else                                      { push @pos, $a; }
    }
    return (\@pos, \%flags);
}

sub _cmd_ui_list ($class, @argv) {
    binmode(STDOUT, ':encoding(UTF-8)');
    print "Shareable Lyn Perl UI Components:\n\n";
    for my $item (@{ Lyn::Ui::UiKit->catalog }) {
        printf "  %-14s v%-6s %s\n", $item->{name}, $item->{version}, $item->{description};
        print '  ' . (' ' x 22) . 'Tags: ' . join(', ', @{ $item->{tags} }) . "\n\n";
    }
    print "Install into your project: lynp ui:add <Component> [dir]\n";
    print "Export your own to share:  lynp ui:export <file.lynp> [--out=dist/ui/Name.lyn-ui.json]\n";
    print "Install a shared bundle:   lynp ui:install <bundle.lyn-ui.json> [dir]\n";
    return 0;
}

sub _cmd_make_crud ($class, @argv) {
    my ($pos, $flags) = _parse_flags(@argv);
    my $model = $pos->[0];
    unless (defined $model && length $model) {
        warn "Usage: lynp make:crud <Model> [dir] [--fields=title:string,price:float,notes:text:nullable] [--virtual] [--auth] [--force]\n";
        return 1;
    }
    my $config = Lyn::Config->load($pos->[1] // '.');

    # Without --fields the columns come from the database, so connect the way the app does (its bootstrap.pl)
    my $fields = defined($flags->{fields}) ? Lyn::Ui::Scaffold->parse_fields($flags->{fields}) : undef;
    if (!$fields || !@$fields) {
        my $boot = $config->bootstrap;
        if (defined($boot) && -f $boot) {
            local $@;
            my $r = do $boot;
            if (!defined($r) && ($@ || $!)) {
                my $why = $@ || "$!";
                $why =~ s/\s+\z//;
                warn "Warning: could not run $boot to read the table's columns:\n  $why\n";
            }
        }
    }

    my $res = Lyn::Ui::Scaffold->generate_crud(
        $model,
        pages_dir => File::Spec->catdir($config->ui_dir, 'pages'),
        fields    => $fields,
        virtual   => $flags->{virtual},
        auth      => $flags->{auth},
        overwrite => $flags->{force},
    );
    print "Generated CRUD page: $res->{path}\n";
    print "  Route:     $res->{route}\n";
    print "  Component: $res->{component}\n";
    print "  Table:     $res->{table}\n";
    print "  Fields:    " . join(', ', map { "$_->{name}:$_->{type}" . ($_->{options} ? "(" . join("|", @{ $_->{options} }) . ")" : "") . ($_->{required} ? '' : ' (optional)') } @{ $res->{fields} }) . "\n";
    print "  Mode:      " . ($flags->{virtual} ? 'VirtualList (up to 500 rows, rendered as you scroll)' : 'Paginated table (search, sort and paging in SQL)') . "\n";
    print "  Access:    " . ($flags->{auth} ? 'signed-in users only (auth())' : 'anyone who can open the page (add --auth to require sign-in)') . "\n";
    if ($res->{guessed_fields}) {
        warn "\nWarning: no columns found for table '$res->{table}', so the page uses placeholder fields (name, status).\n"
           . "  Create the table first (and register the database in bootstrap.pl), then run again with --force,\n"
           . "  or list the fields yourself: lynp make:crud $model --fields=title:string,done:bool --force\n";
    }
    return 0;
}

# (migrator, migrations folder) of the app in $dir, connected the way it connects: by its bootstrap.pl
sub _migrator ($dir) {
    my $config = Lyn::Config->load($dir // '.');
    my $proj = Lyn::Project->new($config);
    $proj->_use_app_lib;
    $proj->_run_bootstrap;
    require Lyn::Db;
    die "no database: register one in bootstrap.pl (Lyn::Db->register(sub { Lyn::Db->connect('storage/app.sqlite3') }))\n"
        unless Lyn::Db->has_connection;
    return (Lyn::Db::Migrator->new, _migrations_dir($config));
}

sub _migrations_dir ($config) { return File::Spec->catdir($config->root, 'database', 'migrations') }

sub _cmd_migrate ($class, @argv) {
    my ($pos) = _parse_flags(@argv);
    my ($m, $path) = _migrator($pos->[0]);
    my $ran = $m->migrate($path);
    print "Migrated: $_\n" for @$ran;
    print "Nothing to migrate.\n" unless @$ran;
    return 0;
}

sub _cmd_migrate_status ($class, @argv) {
    my ($pos) = _parse_flags(@argv);
    my ($m, $path) = _migrator($pos->[0]);
    my $list = $m->status($path);
    print "Migrations (" . scalar(@$list) . "):\n";
    printf "  %-8s %s%s\n", $_->{ran} ? "batch $_->{batch}" : 'pending', $_->{name}, $_->{missing} ? '  (not in database/migrations)' : ''
        for @$list;
    return 0;
}

sub _cmd_migrate_rollback ($class, @argv) {
    my ($pos, $flags) = _parse_flags(@argv);
    my $steps = $flags->{steps} // 1;
    die "--steps must be a number from 1\n" unless $steps =~ /\A[1-9]\d{0,5}\z/;
    my ($m, $path) = _migrator($pos->[0]);
    my $undone = $m->rollback($path, steps => $steps);
    print "Rolled back: $_\n" for @$undone;
    print "Nothing to roll back.\n" unless @$undone;
    return 0;
}

sub _cmd_make_migration ($class, @argv) {
    my ($pos) = _parse_flags(@argv);
    my $name = $pos->[0];
    unless (defined $name && $name =~ /\A[A-Za-z]\w*\z/) {
        warn "Usage: lynp make:migration <name> [dir]   (create_notes, add_due_date_to_notes)\n";
        return 1;
    }
    print 'Created ' . _make_migration(Lyn::Config->load($pos->[1] // '.'), $name) . "\n";
    return 0;
}

sub _make_migration ($config, $name) {
    my $dir = _migrations_dir($config);
    make_path($dir);
    my ($up, $down);
    if ($name =~ /\Acreate_(\w+?)(?:_table)?\z/i) {
        ($up, $down) = (<<"UP", "\$schema->drop_if_exists('$1');");
\$schema->create('$1', sub (\$t) {
            \$t->id;
            \$t->string('title');
            \$t->timestamps;
        });
UP
    } elsif ($name =~ /\Aadd_(\w+)_to_(\w+?)(?:_table)?\z/i) {
        ($up, $down) = ("\$schema->table('$2', sub (\$t) { \$t->string('$1')->nullable; });", "\$schema->table('$2', sub (\$t) { \$t->drop_column('$1'); });");
    } else {
        ($up, $down) = ("\$schema->raw('...');", "\$schema->raw('...');");
    }
    chomp $up;
    my $path = File::Spec->catfile($dir, POSIX::strftime('%Y_%m_%d_%H%M%S', localtime) . "_$name.pl");
    die "$path exists already\n" if -e $path;
    _write($path, <<"MIGRATION");
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

return {
    up => sub (\$schema, \$db) {
        $up
    },
    down => sub (\$schema, \$db) {
        $down
    },
};
MIGRATION
    return $path;
}

sub _cmd_make_model ($class, @argv) {
    my ($pos, $flags) = _parse_flags(@argv);
    my $model = $pos->[0];
    unless (defined $model && $model =~ /\A[A-Z]\w*(?:::[A-Z]\w*)*\z/) {
        warn "Usage: lynp make:model <Model> [dir] [--migration]   (Note, App::Note)\n";
        return 1;
    }
    my $config = Lyn::Config->load($pos->[1] // '.');
    my @parts  = split /::/, $model;
    my $table  = Lyn::Ui::Scaffold::_snake(Lyn::Ui::Scaffold::_pluralize($parts[-1]));
    my $file   = File::Spec->catfile($config->root, 'lib', @parts) . '.pm';
    die "$file exists already (--force overwrites it)\n" if -e $file && !$flags->{force};
    make_path(File::Basename::dirname($file));
    _write($file, <<"MODEL");
package $model;
use strict;
use warnings;
use Lyn::Db;
our \@ISA = ('Lyn::Db::Model');

sub table_name   { '$table' }
sub fillable     { qw(title) }      # the columns create() and update_by_id() may write
sub live_channel { '$table' }       # live('$table', ...) refreshes after every write

# sub relations { { user => [belongs_to => 'User'], comments => [has_many => 'Comment'] } }
# sub hidden    { qw(secret_column) }

1;
MODEL
    print "Created $file\n";
    print 'Created ' . _make_migration($config, "create_$table") . "\n" if $flags->{migration};
    print "Use it: use $model; $model->all\n";
    return 0;
}

sub _cmd_ui_add ($class, @argv) {
    my ($pos, $flags) = _parse_flags(@argv);
    my $name = $pos->[0];
    unless (defined $name) {
        warn "Usage: lynp ui:add <Component> [dir] [--force]\n";
        return 1;
    }
    my $dest = Lyn::Ui::UiKit->components_dir(Lyn::Config->load($pos->[1] // '.'));
    my $path = Lyn::Ui::UiKit->add($name, $dest, overwrite => $flags->{force});
    print "Added UI component: $path\n";
    return 0;
}

sub _cmd_ui_export ($class, @argv) {
    my ($pos, $flags) = _parse_flags(@argv);
    my $file = $pos->[0];
    unless (defined $file) {
        warn "Usage: lynp ui:export <file.lynp> [--out=path.lyn-ui.json] [--name=N] [--version=1.0.0] [--author=A] [--description=D] [--tags=a,b]\n";
        return 1;
    }
    my $name = $flags->{name} // basename($file, '.lynp');
    my $out  = $flags->{out} // File::Spec->catfile('dist', 'ui', "$name.lyn-ui.json");
    my %meta = (name => $name, out => $out);
    $meta{$_} = $flags->{$_} for grep { defined $flags->{$_} } qw(version author description license);
    $meta{tags} = [ grep { length } map { s/^\s+|\s+$//gr } split /,/, $flags->{tags} ] if defined $flags->{tags};
    my $bundle = Lyn::Ui::UiKit->export($file, %meta);
    print "Exported shareable UI bundle: $out\n";
    print '  Components: ' . join(', ', @{ $bundle->{components} }) . "\n";
    return 0;
}

sub _cmd_ui_install ($class, @argv) {
    my ($pos, $flags) = _parse_flags(@argv);
    my $bundle = $pos->[0];
    unless (defined $bundle) {
        warn "Usage: lynp ui:install <bundle.lyn-ui.json> [dir] [--force]\n";
        return 1;
    }
    my $dest = Lyn::Ui::UiKit->components_dir(Lyn::Config->load($pos->[1] // '.'));
    my $path = Lyn::Ui::UiKit->install($bundle, $dest, overwrite => $flags->{force});
    print "Installed UI component: $path\n";
    print "Review installed code before running it: bundles from others execute in your app.\n";
    return 0;
}

# For `lynp new`: never over a file that is there already
sub _write_new ($path, $content) {
    if (-e $path || -l $path) {
        print "Kept existing $path\n";
        return;
    }
    _write($path, $content);
}

sub _write ($path, $content) {
    open my $fh, '>:raw', $path or die "Cannot write $path: $!";
    print $fh $content;
    close $fh;
}

1;
