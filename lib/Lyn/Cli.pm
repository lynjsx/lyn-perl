package Lyn::Cli;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Lyn::SourceFile;
use File::Spec;
use Cwd ();
use Encode ();
use File::Basename ();
use File::Path qw(make_path);
use Scalar::Util ();
use JSON::PP qw(encode_json);

use Lyn;
use Lyn::Config;
use Lyn::Project;
use Lyn::Db;
use Lyn::Db::NewMigration;
use Lyn::Http::App;
use Lyn::Http::DevServer;
use Lyn::Compiler::FileCompiler;
use Lyn::Lsp::Server;
use Lyn::Ui::UiKit;
use Lyn::Ui::Scaffold;
use POSIX ();

# What bin/lynp runs: a command's exit code. A problem is one line on STDERR, and 1.
sub main ($class, @argv) { return $class->run(@argv) }
sub run ($class, @argv)  { return $class->_or_say(sub { $class->_run(@argv) }) }

sub _or_say ($class, $call) {
    my $rc = eval { $call->() };
    return $rc if defined $rc;
    my $why = "$@" =~ s/\s+\z//r;
    warn +($why =~ /\AUsage: / ? '' : 'Error: ') . "$why\n";
    return 1;
}

# Every command: [name, what follows it, its options (a name that ends in = takes a value), what it does]. An option that
# isn't here is refused, and so is an argument too many.
my @COMMANDS = (
    [ 'new',              '<folder>',           [qw(default minimal api saas preset= ext=)],       "Make an app: with sign-in and a dashboard, or --minimal, --api, --saas (projects and\nsettings). --ext=lpl names its source files .lpl" ],
    [ 'serve',            '[folder]',           [qw(port= host= split= only=)],            "Run the app where you develop, with Lyn Studio and the Admin Console" ],
    [ 'check',            '[folder]',           [qw(format= json)],                       'Compile and check all .lynp and .lpl files (--format=text|json|github)' ],
    [ 'build',            '[folder]',           [],                                       'Check the app and compile it into .lyn-cache/ for a server (also: cache)' ],
    [ 'clear',            '[folder]',           [],                                       'Delete what build and serve wrote into .lyn-cache/' ],
    [ 'list',             '[folder]',           [qw(json)],                               'List pages, JSON endpoints and server functions' ],
    [ 'compile',          '<file.lynp>',        [qw(js)],                                 'Print the Perl (or with --js the JavaScript) of a file' ],
    [ 'migrate',          '[folder]',           [],                                       'Run the migrations that have not run yet' ],
    [ 'migrate:rollback', '[folder]',           [qw(steps=)],                             'Undo the last batch (or the last N: --steps=N)' ],
    [ 'migrate:status',   '[folder]',           [],                                       'List the migrations and whether they ran' ],
    [ 'make:page',        '<path> [folder]',    [],                                       'Create a page: about, or blog/[slug] for /blog/:slug' ],
    [ 'make:component',   '<Name> [folder]',    [],                                       'Create ui/components/<Name>.lynp' ],
    [ 'make:migration',   '<name> [folder]',    [],                                       'Create database/migrations/<time>_<name>.pl (create_notes, add_color_to_notes)' ],
    [ 'make:model',       '<Model> [folder]',   [qw(migration force)],                    'Create app/<Model>.pm (--migration: and the migration of its table)' ],
    [ 'make:crud',        '<Model> [folder]',   [qw(fields= virtual auth public force)],  "Create a page that lists, adds, changes and deletes a table's rows, and the migration\nof a new table: --fields=title:string,price:float,notes:text:nullable. Who is signed in\nmay open it (--public: everybody)" ],
    [ 'ui:list',          '',                   [],                                       'List the components of the UI kit' ],
    [ 'ui:add',           '<Component> [folder]', [qw(all force)],                        'Copy a component of the UI kit into ui/components/ (--all: every one)' ],
    [ 'ui:export',        '<file.lynp>',        [qw(out= name= version= author= description= license= tags=)], 'Pack a component as a .lyn-ui.json file to share' ],
    [ 'ui:install',       '<file.lyn-ui.json> [folder]', [qw(force)],                    'Install a shared component into ui/components/' ],
    [ 'schedule:list',    '[folder]',           [],                                       'List the scheduled tasks and when they run next' ],
    [ 'schedule:run',     '[folder]',           [qw(studio=)],                            'Run the tasks that are due' ],
    [ 'schedule:work',    '[folder]',           [],                                       'Run due tasks every minute, without cron' ],
    [ 'queue:work',       '[folder]',           [qw(once)],                               'Process queued jobs (--once: those there are)' ],
    [ 'queue:status',     '[folder]',           [],                                       'Count the jobs by status' ],
    [ 'queue:failed',     '[folder]',           [],                                       'List the failed jobs with their errors' ],
    [ 'queue:retry',      '<id|all> [folder]',  [],                                       'Queue failed jobs again' ],
    [ 'lsp',              '',                   [qw(stdio)],                              'Run the language server for editors' ],
    [ 'version',          '',                   [],                                       'Print the version' ],
    [ 'help',             '[command]',          [],                                       'Print this, or how a command is used' ],
);
my %COMMAND = map { $_->[0] => $_ } @COMMANDS;
my %ALIAS   = (cache => 'build', dev => 'serve', '--version' => 'version', '-v' => 'version', '--help' => 'help', '-h' => 'help');
my %SHORT   = (serve => { p => 'port', h => 'host' }, check => { f => 'format' });

sub _run ($class, @argv) {
    my $said = shift @argv // 'help';
    my $name = $ALIAS{$said} // $said;
    my $command = $COMMAND{$name}
        or die 'lynp has no command ' . _shown($said) . '. It has ' . join(', ', map { $_->[0] } @COMMANDS) . ": see lynp help\n";
    return $class->_usage($command) if $name ne 'help' && grep { $_ eq '--help' } @argv;
    my ($pos, $flags) = _arguments($command, @argv);
    return $class->_cmd_clear(_app_folder($pos->[0])) if $name eq 'clear';
    my $method = '_cmd_' . $name =~ tr/:/_/r;
    return $class->$method($pos, $flags);
}

# (arguments, { option => value }) of a command line, or it dies with what is wrong with it
sub _arguments ($command, @argv) {
    my ($name, $takes, $options) = @$command;
    my %known = map { s/=\z//r => /=\z/ ? 1 : 0 } @$options;
    my (@pos, %flags);
    while (@argv) {
        my $arg = shift @argv;
        if ($arg eq '--') { push @pos, @argv; last }
        if ($arg !~ /\A-./) { push @pos, $arg; next }
        my ($option, $value) = $arg =~ /\A--?([^=]+)(?:=(.*))?\z/s;
        $option = $SHORT{$name}{$option} // '' if defined $option && $arg !~ /\A--/;
        die "lynp $name has no option " . _shown($arg =~ s/=.*//sr)
            . (%known ? '. It has ' . join(', ', map { '--' . s/=\z//r } grep { $_ ne 'studio=' } @$options) : '') . ": see lynp help $name\n"
            unless defined $option && exists $known{$option};
        if ($known{$option}) {
            $value //= shift @argv;
            die "--$option needs a value: --$option=...\n" unless defined $value;
        } elsif (defined $value) {
            die "--$option takes no value\n";
        }
        $flags{$option} = $value // 1;
    }
    my $most = () = $takes =~ /[<\[]/g;
    if ($name eq 'make:crud') {    # (name:string after the model is a field)
        my @fields = grep { /\A\w+:/ && !/::/ } @pos[1 .. $#pos];
        @pos = ($pos[0] // (), grep { !/\A\w+:/ || /::/ } @pos[1 .. $#pos]);
        $flags{fields} = join ',', $flags{fields} // (), @fields if @fields;
    }
    die "lynp $name: " . _shown($pos[$most]) . " is one argument too many. Usage: lynp $name $takes\n" =~ s/ +$//r if @pos > $most;
    return (\@pos, \%flags);
}

sub _shown ($text) { return $text =~ /\A[\w.:\/=\[\]+~-]{1,300}\z/ ? $text : "'" . (substr($text, 0, 300) =~ s/[^\x20-\x7e\x80-\xff]/?/gr) . "'" }

sub _usage ($class, $command) {
    my ($name, $takes, $options, $what) = @$command;
    print "Usage: lynp $name" . join('', map { length ? " $_" : () } $takes, map { /\A(.*)=\z/ ? "[--$1=...]" : "[--$_]" } grep { $_ ne 'studio=' } @$options) . "\n\n$what\n";
    return 0;
}

# A command that can't do anything without its first argument
sub _needs ($command, $example) {
    my ($name, $takes) = @{ $COMMAND{$command} };
    die "Usage: lynp $name $takes   ($example)\n";
}

sub _cmd_version ($class, @) {
    print "lyn-perl v" . Lyn->version . " (Perl $^V)\n";
    return 0;
}

sub _cmd_help ($class, $pos = [], @) {
    if (defined $pos->[0]) {
        my $command = $COMMAND{ $ALIAS{ $pos->[0] } // $pos->[0] } or die 'lynp has no command ' . _shown($pos->[0]) . ": see lynp help\n";
        return $class->_usage($command);
    }
    print "lynp: the command line of Lyn Perl (.lynp and .lpl files)\n\nUsage:\n";
    for my $command (@COMMANDS) {
        my ($name, $takes, undef, $what) = @$command;
        my ($first, @more) = split /\n/, $what;
        printf "  lynp %-32s %s\n", "$name $takes", $first;
        printf "  %-37s %s\n", '', $_ for @more;
    }
    print "\nThe options of a command: lynp help <command>. [folder] is the app's, and the one you are in without it.\n";
    return 0;
}

# The app that a command is for: its folder (the one given, or the one above it with a lyn.json). Without one nothing is
# made: there is only something to say.
sub _app_folder ($dir) {
    $dir //= '.';
    die 'There is no folder ' . _shown($dir) . "\n" unless -d $dir;
    return Lyn::Config->find_root($dir)
        // die 'There is no lyn.json in ' . Cwd::realpath($dir) . ' or above: ' . _command() . " new my-app makes an app\n";
}

sub _config ($dir) { return Lyn::Config->load(_app_folder($dir)) }

# How a printed command names this program: lynp when that is what the shell finds by it, otherwise its path
sub _command () {
    my $me = Cwd::realpath($0) // '';
    return 'lynp' unless File::Basename::basename($me) =~ /\Alynp/ && -x $me;
    my ($found) = grep { -x $_ && !-d _ } map { "$_/lynp" } grep { length } split /:/, $ENV{PATH} // '';
    return 'lynp' if defined $found && (Cwd::realpath($found) // '') eq $me;
    return _quoted(File::Spec->rel2abs($0));
}

# A text as the shell takes it
sub _quoted ($text) { return $text =~ m{\A[\w./~+][\w./~+-]*\z} ? $text : "'" . $text =~ s/'/'\\''/gr . "'" }

sub _cmd_new ($class, $pos, $flags) {
    my $target = $pos->[0] // _needs('new', 'lynp new my-app');
    require Lyn::Cli::NewApp;
    my @asked = ((grep { $flags->{$_} } qw(default minimal api saas)), $flags->{preset} // ());
    die 'One starter at a time: ' . join(' or ', map { "--$_" } @asked) . "\n" if @asked > 1;
    my $app  = Lyn::Cli::NewApp->create($target, preset => $asked[0] // 'default', extension => $flags->{ext});
    my $lynp = _command();
    print 'Created the app ' . Encode::encode('UTF-8', $app->{name}) . " in $app->{root}\n";
    print "  + $_\n" for @{ $app->{created} };
    print "\nNext steps:\n  cd " . _quoted($target =~ /\A-/ ? "./$target" : $target) . "\n";
    print "  $lynp migrate\n" if $app->{migrates};
    print "  $lynp serve\n";
    print "  Open http://127.0.0.1:8080" . ($app->{preset} eq 'api' ? '/api/health' : '') . "\n";
    print "  Lyn Studio, for developing: http://127.0.0.1:8080/_lyn/studio\n";
    print "\nBefore that: the app's database needs the sqlite3 tool. " . Lyn::Db->sqlite_hint . ".\n" if $app->{migrates} && !Lyn::Db->has_sqlite_tool;
    return 0;
}

sub _cmd_serve ($class, $pos, $flags) {
    my ($port, $host, $split) = ($flags->{port}, $flags->{host}, $flags->{split} // $flags->{only});
    die "--port must be a number from 1 to 65535 (or 0 for any free port)\n"
        if defined $port && ($port !~ /\A[0-9]{1,5}\z/ || $port > 65_535);
    my $dir = _app_folder($pos->[0]);
    local $Lyn::Config::DEV_SERVER = 1;    # (an app that was built is still one that is developed here)
    # Before the app is built: an `api` node reads its role to require signed calls (and a secret in production)
    if (defined $split) {
        $ENV{LYN_SPLIT_ROLE} = $split;
        print "Lyn Perl split service role: $split\n";
    }
    # The app's own app.psgi when it has one (its middleware, sessions...), otherwise the app as from_dir builds it
    my ($app, $config, $psgi) = _serve_app($dir);
    _keep_for_studio($config)->start if $config->dev && $config->studio && !$config->is_production;
    my $srv = Lyn::Http::DevServer->new(
        app   => $app,
        host  => $host // $config->host,
        port  => defined($port) ? int($port) : $config->port,
        note  => defined $psgi ? "Lyn Perl: running $psgi\n" : undef,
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

# (app, config, the app.psgi it is from) for `lynp serve`: app.psgi's answer (a PSGI app or a Lyn::Http::App) when the directory has one
sub _serve_app ($dir) {
    my $psgi = File::Spec->rel2abs(File::Spec->catfile($dir, 'app.psgi'));
    unless (-f $psgi) {
        my $app = Lyn::Http::App->from_dir($dir);
        return ($app, $app->config);
    }
    open(my $file, '<', $psgi) or die "lynp serve: can't read $psgi: $!\n";
    close $file;
    my $app = do {
        package main;
        local $0 = $psgi;
        my $res = do $psgi;
        die "lynp serve: $psgi failed: $@" if $@;
        $res;
    };
    if (ref($app) eq 'CODE') {
        return ($app, Lyn::Config->load($dir), $psgi);
    }
    if (Scalar::Util::blessed($app) && $app->isa('Lyn::Http::App')) {
        return ($app, $app->config, $psgi);
    }
    die "lynp serve: $psgi must return a PSGI app (Lyn::Http::App->from_dir(...)->to_psgi) or a Lyn::Http::App\n";
}

sub _cmd_queue_work ($class, $pos, $flags) {
    _keep_for_studio(Lyn::Project->new(_config($pos->[0]))->load->config);
    if ($flags->{once}) {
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

sub _cmd_schedule_work ($class, $pos, @) {
    _keep_for_studio(Lyn::Project->new(_config($pos->[0]))->load->config);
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

sub _cmd_schedule_list ($class, $pos, @) {
    Lyn::Project->new(_config($pos->[0]))->load;
    my $tasks = Lyn::Schedule->tasks;
    if (!@$tasks) { print "No scheduled tasks.\n"; return 0 }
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

sub _cmd_queue_status ($class, $pos, @) {
    Lyn::Project->new(_config($pos->[0]))->load;
    Lyn::Queue->manager->_load_persisted if defined Lyn::Queue->manager->{storage_dir};
    my $s = Lyn::Queue->stats;
    printf "queued %d  running %d  completed %d  failed %d\n", @$s{qw(queued running completed failed)};
    return 0;
}

sub _cmd_queue_failed ($class, $pos, @) {
    Lyn::Project->new(_config($pos->[0]))->load;
    Lyn::Queue->manager->_load_persisted if defined Lyn::Queue->manager->{storage_dir};
    my $failed = [ sort { ($a->{created_at} // 0) <=> ($b->{created_at} // 0) } @{ Lyn::Queue->failed_jobs } ];
    if (!@$failed) { print "No failed jobs.\n"; return 0 }
    print "Failed jobs (" . scalar(@$failed) . "):\n";
    printf "  %s  %-16s %d attempt(s)  %s\n", $_->{id}, $_->{name}, $_->{attempts}, $_->{error} // '' for @$failed;
    return 0;
}

sub _cmd_queue_retry ($class, $pos, @) {
    my $id = $pos->[0] // _needs('queue:retry', 'lynp queue:retry all');
    Lyn::Project->new(_config($pos->[1]))->load;
    my $done = Lyn::Queue->retry($id);
    print @$done ? 'Queued again: ' . join(', ', @$done) . "\n" : "No failed job $id.\n";
    return @$done ? 0 : 1;
}

sub _cmd_schedule_run ($class, $pos, $flags) {
    my $dir = _app_folder($pos->[0]);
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

sub _cmd_check ($class, $pos, $flags) {
    my $format = $flags->{json} ? 'json' : $flags->{format} // 'text';
    die "--format is text, json or github\n" unless $format =~ /\A(?:text|json|github)\z/;
    my $proj = Lyn::Project->new(_config($pos->[0]));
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

sub _cmd_list ($class, $pos, $flags) {
    my $proj = Lyn::Project->new(_config($pos->[0]))->load;
    my $data = {
        pages     => [ map { { pattern => $_->{pattern}, component => $_->{comp}, file => $_->{file} } } @{ $proj->page_routes } ],
        endpoints => [ map { { methods => $_->{methods}, pattern => $_->{pattern}, fn => $_->{name} } } @{ $proj->endpoints } ],
        rpcs      => [ map { { name => $_->{name}, file => $_->{file}, line => $_->{line}, callers => $_->{callers} } }
            @{ $proj->server_registry->callable } ],
    };
    if ($flags->{json}) {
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

sub _cmd_compile ($class, $pos, $flags) {
    my $file = $pos->[0] // _needs('compile', 'lynp compile ui/pages/index.lynp --js');
    die 'There is no file ' . _shown($file) . "\n" unless -f $file;
    my $c = Lyn::Compiler::FileCompiler->compile_file($file);
    binmode(STDOUT, ':encoding(UTF-8)');
    if ($flags->{js}) {
        print $c->{js_browser_fn};
        print $c->{js_components}{$_} for sort keys %{ $c->{js_components} };
    } else {
        print $c->{perl_code};
    }
    return 0;
}

sub _cmd_build ($class, $pos, @) {
    my $proj = Lyn::Project->new(_config($pos->[0]))->load;
    die "nothing was cached: put lyn.json right first\n" if @{ $proj->config->problems };    # (named already)
    my $n    = $proj->write_cache;
    print "Cached $n compiled file(s) into " . $proj->config->cache_dir . "\n";
    print "It is built for a server: without LYN_ENV or APP_ENV it runs in production there (Starman, plackup and the like).\n";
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

sub _cmd_lsp ($class, @) {
    Lyn::Lsp::Server->new->run;
    return 0;
}

sub _cmd_ui_list ($class, @) {
    binmode(STDOUT, ':encoding(UTF-8)');
    print "Shareable Lyn Perl UI Components:\n\n";
    for my $item (@{ Lyn::Ui::UiKit->catalog }) {
        printf "  %-14s v%-6s %s\n", $item->{name}, $item->{version}, $item->{description};
        print '  ' . (' ' x 22) . 'Tags: ' . join(', ', @{ $item->{tags} }) . "\n\n";
    }
    print "Install into your project: lynp ui:add <Component> [dir], or lynp ui:add --all\n";
    print "Export your own to share:  lynp ui:export <file.lynp> [--out=dist/ui/Name.lyn-ui.json]\n";
    print "Install a shared bundle:   lynp ui:install <bundle.lyn-ui.json> [dir]\n";
    return 0;
}

sub _cmd_make_crud ($class, $pos, $flags) {
    my $model  = $pos->[0] // _needs('make:crud', 'lynp make:crud Product --fields=name:string,price:float');
    die "--auth and --public: only one of them\n" if $flags->{auth} && $flags->{public};
    my $config = _config($pos->[1]);
    my $pages  = $config->pages_dir // die "this project has no pages folder (\"pages\": false in lyn.json)\n";
    my $fields = defined($flags->{fields}) ? Lyn::Ui::Scaffold->parse_fields($flags->{fields}) : undef;

    # The app as it runs: its database (without --fields the columns come from there), and the names it has already
    my $project = Lyn::Project->new($config);
    if (!eval { local $Lyn::Db::Migrator::HELD = 'all'; $project->load; 1 }) {
        my $why = "$@" =~ s/\s+\z//r;
        warn "Warning: could not run the app" . ($fields && @$fields ? '' : " to read the table's columns") . ":\n  $why\n";
        undef $project;
    }

    my $res = Lyn::Ui::Scaffold->generate_crud(
        $model,
        pages_dir => $pages,
        fields    => $fields,
        virtual   => $flags->{virtual},
        auth      => !$flags->{public},
        public    => $flags->{public},
        overwrite => $flags->{force},
        extension => $config->extension,
        project   => $project,
        migrations_dir => $config->migrations_dir,
    );
    print "Generated CRUD page: $res->{path}\n";
    print "Migration: $res->{migration}\n" if defined $res->{migration};
    print "  Route:     $res->{route}\n";
    print "  Component: $res->{component}\n";
    print "  Table:     $res->{table}\n";
    print "  Fields:    " . join(', ', map { "$_->{name}:$_->{type}" . ($_->{options} ? "(" . join("|", @{ $_->{options} }) . ")" : "") . ($_->{required} ? '' : ' (optional)') } @{ $res->{fields} }) . "\n";
    print "  Mode:      " . ($flags->{virtual} ? 'VirtualList (up to 500 rows, rendered as you scroll)' : 'Paginated table (search, sort and paging in SQL)') . "\n";
    warn "Warning: the fields are examples (name, status), as the table '$res->{table}' isn't there and --fields wasn't given.\n"
       . "  With your own: lynp make:crud $model --fields=title:string,done:bool --force\n" if $res->{guessed_fields};
    my ($lynp, $here) = (_command(), 'http://127.0.0.1:' . $config->port);
    print "\nNext steps:\n";
    print "  $lynp migrate\n" if $res->{migrates};
    print "  $lynp serve\n  Open $here$res->{route}\n\n";
    print _who_may_open($res, $config, $here);
    return 0;
}

# Who may open the page that was made, and how one gets in
sub _who_may_open ($res, $config, $here) {
    return "Everybody may open the page and change its rows (--public).\n" if !$res->{auth};
    my $admins = $res->{auth} eq 'admin';
    my $who    = $admins ? 'Only an account with the role admin may open the page' : 'Whoever is signed in may open the page and change its rows';
    my %page   = map { $_ => 1 } grep { my $name = $_; grep { -f File::Spec->catfile($config->pages_dir, "$name.$_") } Lyn::SourceFile->extensions } qw(login register);
    my $login  = $config->login_path // ($page{login} ? '/login' : undef);
    return "$who, and this app has no sign-in: add one (docs/auth-and-middleware.md, or see the starter of `lynp new`), or run this again with --public --force.\n"
        unless defined $login;
    my $in = $page{register} ? "sign up at $here/register" : "sign in at $here$login";
    return "$who: $in.\n" unless $admins;
    my $sql = "UPDATE users SET role = 'admin' WHERE email = 'you\@example.com'";
    my $how = defined $config->database && !Lyn::Env->get('DB_DSN')
        ? 'sqlite3 ' . _quoted(File::Spec->abs2rel($config->database)) . qq( "$sql") : "$sql;   (in the app's database)";
    return "$who: $in, then give your account the role:\n  $how\n";
}

# The app's config, and the app itself without its pages: what app/boot.pl sets up. It may migrate when the app is
# served; here that waits ($held: see Lyn::Db::Migrator).
sub _boot ($dir, $held) {
    my $config = _config($dir);
    my $proj   = Lyn::Project->new($config);
    require Lyn::Db;
    $proj->_use_app_lib;
    local $Lyn::Db::Migrator::HELD = $held;
    if (!eval { $proj->_run_bootstrap; 1 }) {
        my $why = $@;
        # (it may read a table that these migrations make: with a database the command can go on)
        die $why unless eval { Lyn::Db->has_connection };
    }
    return $config;
}

# (migrator, migrations folder) of the app in $dir, connected the way it connects: by app/boot.pl or lyn.json's database
sub _migrator ($dir, $held = 'all') {
    my $config = _boot($dir, $held);
    die "no database: set \"database\" in lyn.json (\"database/app.sqlite\"), or connect one in app/boot.pl\n"
        unless Lyn::Db->has_connection;
    return (Lyn::Db::Migrator->new, $config->migrations_dir);
}

sub _cmd_migrate ($class, $pos, @) {
    my ($m, $path) = _migrator($pos->[0], 'folder');
    my $ran = $m->migrate($path);
    print "Migrated: $_\n" for @$ran;
    print "Nothing to migrate.\n" unless @$ran;
    return 0;
}

sub _cmd_migrate_status ($class, $pos, @) {
    my ($m, $path) = _migrator($pos->[0]);
    my $list = $m->status($path);
    if (!@$list) { print "No migrations.\n"; return 0 }
    print "Migrations (" . scalar(@$list) . "):\n";
    printf "  %-8s %s%s\n", $_->{ran} ? "batch $_->{batch}" : 'pending', $_->{name}, $_->{missing} ? '  (its file is gone)' : ''
        for @$list;
    return 0;
}

sub _cmd_migrate_rollback ($class, $pos, $flags) {
    my $steps = $flags->{steps} // 1;
    die "--steps must be a number from 1\n" unless $steps =~ /\A[1-9]\d{0,5}\z/;
    my ($m, $path) = _migrator($pos->[0]);
    my $undone = $m->rollback($path, steps => $steps);
    print "Rolled back: $_\n" for @$undone;
    print "Nothing to roll back.\n" unless @$undone;
    return 0;
}

sub _cmd_make_migration ($class, $pos, @) {
    my $name = $pos->[0] // '';
    _needs('make:migration', 'create_notes, add_due_date_to_notes') unless $name =~ /\A[A-Za-z]\w*\z/;
    print 'Created ' . Lyn::Db::NewMigration->write(_config($pos->[1])->migrations_dir, $name) . "\n";
    return 0;
}

# blog/[slug] is ui/pages/blog/[slug].lynp, the page of /blog/:slug
sub _cmd_make_page ($class, $pos, @) {
    my $path = ($pos->[0] // _needs('make:page', 'lynp make:page about')) =~ s{\A/+|/+\z}{}gr;
    $path =~ s/\.\w+\z// if Lyn::SourceFile->is($path);
    my @parts = split m{/}, $path, -1;
    die "A page's path has letters, digits, - and _ between its slashes, or [name] for a value: about, blog/[slug]\n"
        if !@parts || grep { !/\A(?:[A-Za-z0-9][\w-]*|\[[A-Za-z_]\w*\])\z/ } @parts;
    my $config = _config($pos->[1]);
    my $pages  = $config->pages_dir // die "this project has no pages folder (\"pages\": false in lyn.json)\n";
    my @values = map { /\A\[(\w+)\]\z/ ? $1 : () } @parts;
    my $name   = join('', map { ucfirst } grep { length } split /[^A-Za-z0-9]+/, $path) . 'Page';
    $name = "Page$name" if $name =~ /\A\d/;
    my $title  = join ' ', map { ucfirst } split /[^A-Za-z0-9]+/, $parts[-1] =~ s/\A\[|\]\z//gr;
    my $file   = Lyn::SourceFile->target($pages, $path, $config->extension);
    my $params = join ', ', map { "\$$_ = ''" } @values;
    my $shown  = @values ? "\n            <p>" . join(' ', map { "{\$$_}" } @values) . '</p>' : '';
    Lyn::Ui::UiKit::write_new($file, <<"LYNP", 0, 'Page');
sub $name($params) {
    Page->title('$title');

    return (
        <section>
            <h1>$title</h1>$shown
        </section>
    );
}
LYNP
    print "Created $file\n";
    print 'Its address: ' . ('/' . $path =~ s/\[(\w+)\]/:$1/gr) . "\n";
    return 0;
}

sub _cmd_make_component ($class, $pos, @) {
    my $name = $pos->[0] // _needs('make:component', 'lynp make:component PriceTag');
    die "A component's name begins with a capital letter and has letters and digits: PriceTag\n" unless $name =~ /\A[A-Z][A-Za-z0-9]*\z/;
    my $config = _config($pos->[1]);
    my $there  = _components($config)->{$name};
    die "There is a component $name already, in $there\n" if defined $there;
    my $file = Lyn::SourceFile->target($config->components_dir, $name, $config->extension);
    Lyn::Ui::UiKit::write_new($file, <<"LYNP", 0, 'Component');
sub $name(\$children = '') {
    return <div>{\$children}</div>;
}
LYNP
    print "Created $file\nUse it: <$name>...</$name>\n";
    return 0;
}

sub _cmd_make_model ($class, $pos, $flags) {
    my $model = $pos->[0] // '';
    _needs('make:model', 'Note, App::Note') unless $model =~ /\A[A-Z]\w*(?:::[A-Z]\w*)*\z/;
    my $config = _config($pos->[1]);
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
    print 'Created ' . Lyn::Db::NewMigration->write($config->migrations_dir, "create_$table") . "\n" if $flags->{migration};
    print "Use it: use $model; $model->all\n";
    return 0;
}

sub _cmd_ui_add ($class, $pos, $flags) {
    my @names = $flags->{all} ? map { $_->{name} } @{ Lyn::Ui::UiKit->catalog } : ($pos->[0] // _needs('ui:add', 'lynp ui:add DataTable, or lynp ui:add --all'));
    die "--all takes no component\n" if @$pos > ($flags->{all} ? 1 : 2);
    my $config = _config($pos->[ $flags->{all} ? 0 : 1 ]);
    my $dir    = Lyn::Ui::UiKit->components_dir($config);
    for my $name (@names) {
        my $path = eval { Lyn::Ui::UiKit->add($name, $dir, overwrite => $flags->{force}, extension => $config->extension) };
        if (defined $path) { print "Added UI component: $path\n"; next }
        die $@ unless $flags->{all} && $@ =~ /already exists/;    # (--all brings those that are missing)
        print "Kept $name, which is there already\n";
    }
    return 0;
}

sub _cmd_ui_export ($class, $pos, $flags) {
    my $file = $pos->[0] // _needs('ui:export', 'lynp ui:export ui/components/Tag.lynp --author=Ada');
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

sub _cmd_ui_install ($class, $pos, $flags) {
    my $bundle = $pos->[0] // _needs('ui:install', 'lynp ui:install Tag.lyn-ui.json');
    my $config = _config($pos->[1]);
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
