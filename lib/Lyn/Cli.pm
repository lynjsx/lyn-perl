package Lyn::Cli;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Lyn::SourceFile;
use File::Spec;
use File::Path qw(make_path);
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

# What bin/lynp runs: a command's exit code. A problem is one line on STDERR, and 1.
sub main ($class, @argv) { return $class->_or_say(sub { $class->run(@argv) }) }

sub _or_say ($class, $call) {
    my $rc = eval { $call->() };
    return $rc if defined $rc;
    warn 'Error: ' . ("$@" =~ s/\s+\z//r) . "\n";
    return 1;
}

sub run ($class, @argv) {
    my $cmd = shift @argv // 'help';

    return $class->_cmd_version()       if $cmd eq 'version' || $cmd eq '--version' || $cmd eq '-v';
    return $class->_cmd_help()          if $cmd eq 'help'    || $cmd eq '--help'    || $cmd eq '-h';
    return $class->_or_say(sub { $class->_cmd_new(@argv) })      if $cmd eq 'new';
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
    return $class->_or_say(sub { $class->_cmd_ui_list(@argv) })    if $cmd eq 'ui:list';
    return $class->_or_say(sub { $class->_cmd_ui_add(@argv) })     if $cmd eq 'ui:add';
    return $class->_or_say(sub { $class->_cmd_ui_export(@argv) })  if $cmd eq 'ui:export';
    return $class->_or_say(sub { $class->_cmd_ui_install(@argv) }) if $cmd eq 'ui:install';
    return $class->_or_say(sub { $class->_cmd_make_crud(@argv) })  if $cmd eq 'make:crud';
    return $class->_or_say(sub { $class->_cmd_make_model(@argv) })       if $cmd eq 'make:model';
    return $class->_or_say(sub { $class->_cmd_make_migration(@argv) })   if $cmd eq 'make:migration';
    return $class->_or_say(sub { $class->_cmd_migrate(@argv) })          if $cmd eq 'migrate';
    return $class->_or_say(sub { $class->_cmd_migrate_status(@argv) })   if $cmd eq 'migrate:status';
    return $class->_or_say(sub { $class->_cmd_migrate_rollback(@argv) }) if $cmd eq 'migrate:rollback';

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
lynp — Lyn Perl (.lynp, .lpl) CLI

Usage:
  lynp new <dir> [--ext=lpl]             Scaffold a new zero-dep Lyn Perl app
  lynp serve [dir] [--port N] [--host H] [--split=api|ui]  Start DevServer + Lyn Studio + Lyn Admin
  lynp check [dir] [--format text|json|github]             Compile & check all .lynp and .lpl files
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
  lynp make:model <Model> [dir] [--migration]              Create app/<Model>.pm (and the migration of its table)
  lynp make:migration <name> [dir]                         Create database/migrations/<time>_<name>.pl
  lynp migrate [dir]                                       Run the migrations not run yet
  lynp migrate:status [dir]                                List the migrations and whether they ran
  lynp migrate:rollback [dir] [--steps=N]                  Undo the last batch (or the last N)
  lynp version                           Print version
HELP
    return 0;
}

sub _cmd_new ($class, @argv) {
    my ($ext) = map { /\A--ext=(.*)\z/s ? $1 : () } @argv;
    my ($target, @more) = grep { !/\A--ext=/ } @argv;
    unless (defined $target && length($target) && $target !~ /\A-/ && !@more) {
        warn "Usage: lynp new <directory> [--ext=lynp|lpl]\n";
        return 1;
    }
    require Lyn::Cli::NewApp;
    my $app = Lyn::Cli::NewApp->create($target, $ext // Lyn::SourceFile->default_extension);
    print "Created Lyn Perl app in $app->{root}\n";
    print "  + $_\n" for @{ $app->{created} };
    print "Kept existing $_\n" for @{ $app->{kept} };
    print 'Run: lynp serve ' . ($target =~ m{\A[\w./~+-]+\z} ? $target : "'" . $target =~ s/'/'\\''/gr . "'") . "\n";
    return 0;
}

sub _cmd_serve ($class, @argv) {
    my ($dir, $port, $host, $split) = ('.', undef, undef, undef);
    while (@argv) {
        my $a = shift @argv;
        if ($a =~ /\A(?:--port|-p)(?:=(.*))?\z/s)       { $port  = $1 // shift @argv; }
        elsif ($a =~ /\A(?:--host|-h)(?:=(.*))?\z/s)    { $host  = $1 // shift @argv; }
        elsif ($a =~ /\A--(?:split|only)(?:=(.*))?\z/s) { $split = $1 // shift @argv; }
        else                                            { $dir   = $a; }
    }
    die "--port must be a number from 1 to 65535 (or 0 for any free port)\n"
        if defined $port && ($port !~ /\A[0-9]{1,5}\z/ || $port > 65_535);
    die "There is no folder $dir\n" unless -d $dir;
    # Before the app is built: an `api` node reads its role to require signed calls (and a secret in production)
    if (defined $split) {
        $ENV{LYN_SPLIT_ROLE} = $split;
        print "Lyn Perl split service role: $split\n";
    }
    # The app's own app.psgi when it has one (its middleware, sessions...), otherwise the app as from_dir builds it
    my ($app, $config) = _serve_app($dir);
    _keep_for_studio($config)->start if $config->dev && $config->studio && !$config->is_production;
    my $srv = Lyn::Http::DevServer->new(
        app   => $app,
        host  => $host // $config->host,
        port  => defined($port) ? int($port) : $config->port,
        tools => [ $config->dev ? ($config->studio ? 'studio' : (), $config->admin ? 'admin' : ()) : () ],
    );
    $srv->run;
    return 0;
}

# What this process mails, and the tasks it runs, may stay for Studio's Activity pages (only while Studio is in use, never
# in production: Lyn::Dev::ActivityStore)
sub _keep_for_studio ($config) {
    require Lyn::Dev::ActivityStore;
    return Lyn::Dev::ActivityStore->keep_in($config->cache_dir);
}

# (app, config) for `lynp serve`: app.psgi's answer (a PSGI app or a Lyn::Http::App) when the directory has one
sub _serve_app ($dir) {
    my $psgi = File::Spec->rel2abs(File::Spec->catfile($dir, 'app.psgi'));
    unless (-f $psgi) {
        my $app = Lyn::Http::App->from_dir($dir);
        return ($app, $app->config);
    }
    open(my $file, '<', $psgi) or die "lynp serve: can't read $psgi: $!\n";
    close $file;
    print "Lyn Perl: running $psgi\n";
    my $app = do {
        package main;
        local $0 = $psgi;
        my $res = do $psgi;
        die "lynp serve: $psgi failed: $@" if $@;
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
    _keep_for_studio(Lyn::Project->new(Lyn::Config->load($dir))->load->config);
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
    _keep_for_studio(Lyn::Project->new(Lyn::Config->load($dir))->load->config);
    print "Lyn Perl scheduler started (Ctrl+C to stop)...\n";
    my $last = 0;
    while (1) {
        my $minute = int(time() / 60) * 60;
        if ($minute > $last) {
            $last = $minute;
            my $ran = Lyn::Schedule->run_due($minute);    # (it reports what fails)
            if (@$ran) { print scalar(localtime($minute)) . ': ' . join(', ', @$ran) . "\n"; }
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
        my $why  = Lyn::Schedule->problem_of($t);
        my $next = defined($why) ? undef : Lyn::Schedule->next_run($t->{expression});
        printf "  %-14s %-24s %s%s\n", $t->{expression}, $t->{name},
            defined($why) ? "never runs: $why" : 'next ' . (defined($next) ? POSIX::strftime('%Y-%m-%d %H:%M', localtime($next)) : '-'),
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
    my ($pos, $flags) = _parse_flags(@argv);
    my $dir = $pos->[0] // '.';
    # (Studio's Run now: one task, and where to write how it ended)
    if (defined $flags->{studio}) {
        require Lyn::Dev::TaskRuns;
        return Lyn::Dev::TaskRuns->supervise($dir, $flags->{studio}, sub { _scheduled_project($dir) });
    }
    _scheduled_project($dir);
    my $ran = Lyn::Schedule->run_due(time(), failed => \my @failed);
    print @$ran ? 'Ran scheduled task(s): ' . join(', ', @$ran) . "\n" : @failed ? '' : "No scheduled tasks due.\n";
    return @failed ? 1 : 0;
}

sub _scheduled_project ($dir) {
    my $project = Lyn::Project->new(Lyn::Config->load($dir))->load;
    _keep_for_studio($project->config);
    return $project;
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
            print "OK: $res->{files} source file(s) compiled cleanly (0 errors).\n";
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
    die "nothing was cached: put lyn.json right first\n" if @{ $proj->config->problems };    # (named already)
    my $n    = $proj->write_cache;
    print "Cached $n compiled file(s) into " . $proj->config->cache_dir . "\n";
    return 0;
}

sub _cmd_clear ($class, @argv) {
    my $dir  = shift @argv // '.';
    my $proj = Lyn::Project->new(Lyn::Config->load($dir));
    if (!eval { $proj->clear_cache; 1 }) {
        print STDERR $@;
        return 1;
    }
    my $path = $proj->config->cache_dir;
    print "Cleared cache at $path" . (-d $path && !-l $path ? q{ (files that aren't Lyn's stay)} : '') . "\n";
    return 0;
}

sub _cmd_lsp ($class, @argv) {
    Lyn::Lsp::Server->new->run;
    return 0;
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
    my $pages  = $config->pages_dir // die "this project has no pages folder (\"pages\": false in lyn.json)\n";
    my $fields = defined($flags->{fields}) ? Lyn::Ui::Scaffold->parse_fields($flags->{fields}) : undef;

    # The app as it runs: its database (without --fields the columns come from there), and the names it has already
    my $project = Lyn::Project->new($config);
    if (!eval { $project->load; 1 }) {
        my $why = "$@" =~ s/\s+\z//r;
        warn "Warning: could not run the app" . ($fields && @$fields ? '' : " to read the table's columns") . ":\n  $why\n";
        undef $project;
    }

    my $res = Lyn::Ui::Scaffold->generate_crud(
        $model,
        pages_dir => $pages,
        fields    => $fields,
        virtual   => $flags->{virtual},
        auth      => $flags->{auth},
        overwrite => $flags->{force},
        extension => $config->extension,
        project   => $project,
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
           . "  Create the table first (lynp make:migration, lynp migrate), then run again with --force,\n"
           . "  or list the fields yourself: lynp make:crud $model --fields=title:string,done:bool --force\n";
    }
    return 0;
}

# (migrator, migrations folder) of the app in $dir, connected the way it connects: by app/boot.pl or lyn.json's database
sub _migrator ($dir) {
    my $config = Lyn::Config->load($dir // '.');
    my $proj = Lyn::Project->new($config);
    $proj->_use_app_lib;
    $proj->_run_bootstrap;
    require Lyn::Db;
    die "no database: set \"database\" in lyn.json (\"database/app.sqlite\"), or connect one in app/boot.pl\n"
        unless Lyn::Db->has_connection;
    return (Lyn::Db::Migrator->new, $config->migrations_dir);
}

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
    printf "  %-8s %s%s\n", $_->{ran} ? "batch $_->{batch}" : 'pending', $_->{name}, $_->{missing} ? '  (its file is gone)' : ''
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
    my $dir = $config->migrations_dir;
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
    # In app/, or in lib/ where an older app has its modules
    my ($app, $lib, $boot) = map { File::Spec->catfile($config->root, $_) } qw(app lib bootstrap.pl);
    my $file   = File::Spec->catfile(!-d $app && (-d $lib || -f $boot) ? $lib : $app, @parts) . '.pm';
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
    my $config = Lyn::Config->load($pos->[1] // '.');
    my $path = Lyn::Ui::UiKit->add($name, Lyn::Ui::UiKit->components_dir($config), overwrite => $flags->{force}, extension => $config->extension);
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
    my $name = $flags->{name} // Lyn::SourceFile->name($file);
    my $out  = $flags->{out} // File::Spec->catfile('dist', 'ui', "$name.lyn-ui.json");
    my %meta = (name => $name, out => $out);
    $meta{$_} = $flags->{$_} for grep { defined $flags->{$_} } qw(version author description license);
    $meta{tags} = [ grep { length } map { s/^\s+|\s+$//gr } split /,/, $flags->{tags} ] if defined $flags->{tags};
    my $bundle = Lyn::Ui::UiKit->export($file, %meta, components => _components('.'));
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
    my $config = Lyn::Config->load($pos->[1] // '.');
    my $path   = Lyn::Ui::UiKit->install($bundle, Lyn::Ui::UiKit->components_dir($config),
        overwrite => $flags->{force}, extension => $config->extension, components => [ keys %{ _components($config) } ]);
    print "Installed UI component: $path\n";
    print "Review installed code before running it: bundles from others execute in your app.\n";
    return 0;
}

# The components of the project (name => file), for the ones a bundle needs. Read from the files: nothing is run.
sub _components ($config) {
    $config = Lyn::Config->load($config) unless ref $config;
    my %found;
    for my $file (@{ Lyn::Project->new($config)->_discover_files }) {
        open my $fh, '<:raw', $file or next;
        while (my $line = <$fh>) {
            $found{$1} //= $file if $line =~ /\A\s*sub\s+([A-Z]\w*)/;
        }
    }
    return \%found;
}

sub _write ($path, $content) {
    open my $fh, '>:raw', $path or die "Cannot write $path: $!";
    print $fh $content;
    close $fh;
}

1;
