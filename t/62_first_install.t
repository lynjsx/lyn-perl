use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use Cwd ();
use FindBin qw($RealBin);
use lib "$RealBin/lib", "$RealBin/../lib";    # (whole paths: the tests change the folder)
use File::Temp qw(tempdir);
use IO::Socket::INET;
use POSIX ();
use LynTest::App qw(app_dir spew slurp ask json have_sqlite quietly);

use Lyn::Auth;
use Lyn::Cli;
use Lyn::Cli::NewApp;
use Lyn::Db;
use Lyn::Db::NewMigration;
use Lyn::Env;

# The first hour with Lyn, as the README, the guides and the printed next steps say it: `lynp new` with each starter, signing
# up, a page of `lynp make:crud`, migrations, and what refuses to run
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_SPLIT_ROLE LYN_APP_SECRET APP_KEY APP_NAME DB_DSN)};
my $BIN  = Cwd::realpath("$RealBin/../bin/lynp");
my $ROOT = Cwd::realpath(tempdir(CLEANUP => 1));
my $CWD  = Cwd::getcwd();
chdir $ROOT or die $!;
END { chdir $CWD if defined $CWD }

# In a process of its own, as from a shell: (exit code, output, errors)
sub sh ($command) {
    my $code = system("($command) >'$ROOT/.out' 2>'$ROOT/.err'");
    return ($code >> 8, slurp("$ROOT/.out"), slurp("$ROOT/.err"));
}
# (what bin/lynp does, in a child of this process: it is quicker, and its lines are measured)
sub lynp (@argv) {
    my $pid = fork // die $!;
    if (!$pid) {
        open STDOUT, '>', "$ROOT/.out" or die $!;
        open STDERR, '>', "$ROOT/.err" or die $!;
        $0 = $BIN;
        exit Lyn::Cli->main(@argv);
    }
    waitpid $pid, 0;
    return ($? >> 8, slurp("$ROOT/.out"), slurp("$ROOT/.err"));
}
sub fails ($like, @argv) {
    my ($code, $out, $err) = lynp(@argv);
    is($code, 1, join(' ', 'lynp', @argv) . ' ends with 1');
    like($err, $like, 'and says why');
    is(($err =~ tr/\n//), 1, 'in one line') or diag $err;
    return;
}
sub tree ($dir) { return join "\n", sort grep { !m{/\.lyn-cache} } split /\n/, qx(find '$dir') }

# The app in $dir as a server runs it: the app.psgi with its middleware. One process has one app's subs, so each is asked in a
# child: `$work->($app)` prints what it found, one line for each check.
sub in_app ($dir, $work) {
    my $pid = open(my $out, '-|') // die $!;
    if (!$pid) {
        my $ok = eval {
            chdir $dir or die $!;
            open STDERR, '>', "$ROOT/.app-err";
            package main;
            my $app = do "./app.psgi" // die $@ || $!;
            $work->($app);
            1;
        };
        print "died: $@" unless $ok;
        STDOUT->flush;
        POSIX::_exit(0);
    }
    local $/;
    my $said = <$out> // '';
    close $out;
    return $said;
}

# A visitor with cookies: form(path, field => value), get(path), rpc(function, args)
package Visitor {
    sub new ($class, $app) { return bless { app => $app, cookies => {} }, $class }
    sub send ($self, $method, $path, %o) {
        my $cookie = join '; ', map { "$_=$self->{cookies}{$_}" } sort keys %{ $self->{cookies} };
        my $res = LynTest::App::ask($self->{app}, $method, $path, %o, headers => { %{ $o{headers} // {} }, length $cookie ? (Cookie => $cookie) : () });
        for my $line (split /\n/, $res->{headers}{'set-cookie'} // '') {
            my ($name, $value) = $line =~ /\A([^=]+)=([^;]*)/ or next;
            if (length $value) { $self->{cookies}{$name} = $value } else { delete $self->{cookies}{$name} }
        }
        return $res;
    }
    sub get ($self, $path) { return $self->send(GET => $path) }
    sub form ($self, $path, %fields) {
        my $body = join '&', map { "$_=" . $fields{$_} =~ s/([^A-Za-z0-9])/sprintf '%%%02X', ord $1/ger } sort keys %fields;
        return $self->send(POST => $path, body => $body, type => 'application/x-www-form-urlencoded');
    }
    sub rpc ($self, $fn, @args) {
        return $self->send(POST => '/_lyn/rpc', body => JSON::PP->new->utf8->encode({ fn => $fn, args => \@args }), headers => { 'X-Lyn-Rpc' => 1 });
    }
}
package main;

sub at ($res) { return $res->{status} . (defined $res->{headers}{location} ? " $res->{headers}{location}" : '') }

subtest 'what `lynp new` prints' => sub {
    my ($code, $out) = lynp('new', 'my shop');
    is($code, 0, 'an app');
    like($out, qr{\nNext steps:\n  cd 'my shop'\n  (\S+) migrate\n  \1 serve\n  Open http://127\.0\.0\.1:8080\n  Lyn Studio, for developing: http://127\.0\.0\.1:8080/_lyn/studio\n}, 'the steps, in order') or diag $out;
    my ($command) = $out =~ /^  (\S+) migrate$/m;
    is($command, $BIN, 'the program by its path, when the shell has another lynp or none');
    is((stat 'my shop/.env')[2] & 0777, 0600, '.env is private');
    like(slurp('my shop/.gitignore'), qr/^\Q$_\E$/m, "git leaves out $_") for '.env', '.lyn-cache/', 'database/*.sqlite*', 'dist/', 'build/';

    # On the PATH, by a link as people make them: by its name, and nothing lands in the home folder
    mkdir $_ for 'home', 'bin';
    symlink $BIN, 'bin/lynp' or die $!;
    ($code, $out) = sh("HOME='$ROOT/home' PATH='$ROOT/bin':\"\$PATH\" lynp new minimal --minimal");
    like($out, qr/\n  cd minimal\n  lynp serve\n/, 'its name');
    unlike($out, qr/migrate/, 'nothing to migrate in the minimal starter');
    is(join('', glob("$ROOT/home/* $ROOT/home/.[a-z]*")), '', 'the home folder is empty');

    like((lynp('new', "it's", '--api'))[1], qr{^  cd 'it'\\''s'\n.*^  Open http://127\.0\.0\.1:8080/api/health$}ms, 'a quote in the name');
    fails(qr/^Error: 'minimal' holds files already \(\.env\)/, 'new', 'minimal');
    fails(qr/^Error: One starter at a time: --api or --saas$/, 'new', 'both', '--api', '--saas');
    fails(qr/^Error: Unknown starter 'big'\. There are default, minimal, api, saas$/, 'new', 'big', '--preset=big');
    ok(!-e $_, "no $_") for 'both', 'big';
};

subtest 'a machine without sqlite3' => sub {
    local %ENV = (%ENV, PATH => "$ROOT/bin");    # (whole: .env files are read in this process)
    my ($code, $out, $err) = quietly(sub { Lyn::Cli->main('new', 'bare') });
    like($out, qr/Before that: the app's database needs the sqlite3 tool\. .*sudo apt install sqlite3.*brew install sqlite/, 'new names it, with what installs it');
    (undef, undef, $err) = quietly(sub { Lyn::Cli->main('migrate', 'bare') });
    like($err, qr/\AError: .*could not run the sqlite3 command-line tool\. It is missing: install it with `sudo apt install sqlite3`[^\n]*\n\z/s, 'and so does migrate, in a line');
    unlike((quietly(sub { Lyn::Cli->main('new', 'bare2', '--minimal') }))[1], qr/sqlite3/, 'a starter without a table does without');
    Lyn::Db->reset;
};

subtest 'signing up and in' => sub {
    plan skip_all => 'needs the sqlite3 tool' unless have_sqlite();
    lynp('new', 'auth');
    is((lynp('migrate', 'auth'))[0], 0, 'its table');
    is((lynp('check', 'auth'))[0], 0, 'it is right');
    is(in_app('auth', sub ($app) {
        my $v = Visitor->new($app);
        say at($v->get($_)) for '/', '/login', '/register', '/dashboard';
        say at($v->form('/register', name => 'Ann', email => 'ann@example.com', password => 'seven77'));
        say at($v->form('/register', name => 'Ann', email => 'nobody', password => 'long enough'));
        say at($v->form('/register', name => 'Ann', email => ' Ann@Example.com ', password => 'long enough'));
        say $v->get('/dashboard')->{body} =~ /signed in as ann\@example\.com, with the role member/ ? 'known' : 'unknown';
        my $row = Lyn::Db->table('users')->first;
        say join ' ', $row->{email}, $row->{role}, $row->{password} =~ /\Apbkdf2\$600000\$/ ? 'hashed' : 'plain';
        # a role counts from the next request on, and an account that is gone is signed out
        Lyn::Db->table('users')->where('id', 1)->update({ role => 'admin' });
        say $v->get('/dashboard')->{body} =~ /the role admin/ ? 'admin' : 'member';
        say at(Visitor->new($app)->form('/register', name => 'Eve', email => 'ANN@example.com', password => 'long enough'));
        say at($v->form('/logout')), ' ', at($v->get('/dashboard'));
        say at($v->form('/login', email => 'ann@example.com', password => 'wrong'));
        say at($v->form('/login', email => 'nobody@example.com', password => 'wrong'));
        say at($v->form('/login', email => 'ANN@example.com', password => 'long enough', next => '/dashboard?x=1'));
        say at($v->form('/login', email => 'ann@example.com', password => 'long enough', next => $_)) for '//evil.example', '/\\evil.example', 'https://evil.example';
        Lyn::Db->table('users')->where('id', 1)->delete_count;
        say at($v->get('/dashboard'));
        my $status = 0;
        $status = Visitor->new($app)->form('/login', email => '', password => 'x')->{status} for 1 .. 12;
        say $status;
    }), <<'SAID', 'sign-up, sign-in, sign-out') or diag slurp("$ROOT/.app-err");
200
200
200
302 /login?next=/dashboard
302 /register?error=invalid
302 /register?error=invalid
302 /dashboard
known
ann@example.com member hashed
admin
302 /register?error=taken
302 / 302 /login?next=/dashboard
302 /login?failed=1
302 /login?failed=1
302 /dashboard?x=1
302 /dashboard
302 /dashboard
302 /dashboard
302 /login?next=/dashboard
429
SAID

    # An address without an account is answered as late as one with: the least of a few tries in turns
    my $times = in_app('auth', sub ($app) {
        Lyn::Db->table('users')->insert({ name => 'Bo', email => 'bo@example.com', password => Lyn::Auth->hash_password('long enough', iterations => 600_000) });
        my %best;
        for (1 .. 3) {
            for my $who ('bo@example.com', 'none@example.com') {
                my ($from) = times;    # (this process's own time: a busy machine doesn't count)
                Lyn::Auth->attempt($who, 'wrong');
                my $took = (times)[0] - $from;
                $best{$who} = $took if !defined $best{$who} || $took < $best{$who};
            }
        }
        print $best{'none@example.com'} / $best{'bo@example.com'};
    });
    ok($times > 0.6 && $times < 1.6, 'an unknown address takes as long as a known one') or diag $times;
};

subtest 'projects are their owner\'s' => sub {
    plan skip_all => 'needs the sqlite3 tool' unless have_sqlite();
    lynp('new', 'saas', '--saas');
    lynp('migrate', 'saas');
    is((lynp('check', 'saas'))[0], 0, 'it is right');
    is(in_app('saas', sub ($app) {
        my ($ann, $bob, $nobody) = map { Visitor->new($app) } 1 .. 3;
        say at($nobody->get($_)) for '/projects', '/settings', '/dashboard';
        say $nobody->rpc(@$_)->{status} for [ add_project => 'x', 'free' ], [ delete_project => 1 ], [ save_name => 'x' ];
        $_->[0]->form('/register', name => $_->[1], email => "$_->[1]\@example.com", password => 'long enough') for [ $ann, 'Ann' ], [ $bob, 'Bob' ];
        my $names = sub ($res) { return "$res->{status} " . join ',', map { "$_->{name}/$_->{plan}" } @{ JSON::PP->new->decode($res->{body})->{result} // [] } };
        say $names->($ann->rpc(add_project => "Ann's", 'pro'));
        say $names->($ann->rpc(add_project => ' ', 'pro')), $names->($ann->rpc(add_project => 'x', 'gratis'));
        say $names->($bob->rpc(add_project => "Bob's", 'free'));
        say $names->($bob->rpc(delete_project => 1));
        say $bob->get('/projects')->{body} =~ /Ann(?:'|&#0?39;)s/ ? 'sees hers' : 'his own';
        say $ann->get('/projects')->{body} =~ /Ann(?:'|&#0?39;)s/ ? 'hers is there' : 'gone';
        say $ann->rpc(save_name => 'Anna')->{body} =~ /Anna/ ? $ann->get('/settings')->{status} : 'not saved';
        say join ',', map { $_->{name} } @{ Lyn::Db->table('users')->order_by('id')->get };
    }), <<'SAID', 'on the server') or diag slurp("$ROOT/.app-err");
302 /login?next=/projects
302 /login?next=/settings
302 /login?next=/dashboard
401
401
401
200 Ann's/pro
422 422 
200 Bob's/free
200 Bob's/free
his own
hers is there
200
Anna,Bob
SAID
};

subtest 'the JSON starter' => sub {
    plan skip_all => 'needs the sqlite3 tool' unless have_sqlite();
    lynp('new', 'json', '--api');
    lynp('migrate', 'json');
    is(in_app('json', sub ($app) {
        my $ask = sub ($method, $path, $body = undef) { my $r = ask($app, $method, $path, defined $body ? (body => $body) : ()); say "$r->{status} $r->{body}" };
        $ask->(GET => '/api/health');
        $ask->(POST => '/api/items', '{"title":"First"}');
        $ask->(GET => '/api/items');
        $ask->(DELETE => '/api/items/1');
        $ask->(GET => '/api/items');
        say ask($app, POST => '/api/items', body => '{"title":"x"}')->{status};
    }) =~ s/"id":1,"title":"First"/"title":"First","id":1/gr, <<'SAID', 'its endpoints') or diag slurp("$ROOT/.app-err");
200 {"ok":true}
201 {"title":"First","id":1}
200 {"items":[{"title":"First","id":1}]}
200 {"deleted":1}
200 {"items":[]}
422
SAID
};

subtest 'make:crud ends in a page that works' => sub {
    plan skip_all => 'needs the sqlite3 tool' unless have_sqlite();
    lynp('new', 'crud');
    chdir 'crud' or die $!;
    my ($code, $out) = lynp('make:crud', 'Product', 'name:string', 'price:float', 'sold:bool', 'left:int', 'notes:text:nullable', 'created_at:string');
    is($code, 0, 'a page') or diag $out;
    my @files = glob 'database/migrations/*_create_products.pl';
    is(scalar @files, 1, 'and its migration');
    like(slurp($files[0]), qr/\$t->string\('name'\);\s+\$t->float\('price'\);\s+\$t->boolean\('sold'\);\s+\$t->integer\('left'\);\s+\$t->text\('notes'\)->nullable;\s+\$t->timestamps;/, 'with the fields');
    like($out, qr{\nNext steps:\n  (\S+) migrate\n  \1 serve\n  Open http://127\.0\.0\.1:8080/products\n\nWhoever is signed in may open the page and change its rows: sign up at http://127\.0\.0\.1:8080/register\.\n}, 'the next steps') or diag $out;
    my ($step) = $out =~ /^  (.* migrate)$/m;
    like((sh("$^X $step"))[1], qr/Migrated: \S+_create_users\nMigrated: \S+_create_products\n/, 'the first of them');
    is(in_app('.', sub ($app) {
        my $v = Visitor->new($app);
        say at($v->get('/products')), ' ', join ' ', map { $v->rpc(@$_)->{status} } ['list_products'], [ save_product => { name => 'Tea', price => 2 } ], [ delete_product => 1 ];
        $v->form('/register', name => 'Ann', email => 'ann@example.com', password => 'long enough');
        say $v->rpc(save_product => { name => 'Tea', price => 2.5, sold => 1, left => 3 })->{status};
        say $v->get('/products')->{body} =~ /Tea/ ? 'there' : 'missing';
    }), "302 /login?next=/products 401 401 401\n200\nthere\n", 'for who is signed in') or diag slurp("$ROOT/.app-err");
    unlike((lynp('make:crud', 'Product', '--force'))[1], qr/Migration:|migrate/, 'a table that is there needs none');

    # the accounts
    ($code, $out) = lynp('make:crud', 'User');
    like($out, qr/Only an account with the role admin may open the page: sign up at \S+, then give your account the role:\n  (sqlite3 .*)\n/, 'for admins') or diag $out;
    my ($role) = $out =~ /^  (sqlite3 .*)$/m;
    is(scalar(() = slurp('ui/pages/users.lynp') =~ /^auth\('admin'\);$/mg), 4, 'the page and its three functions');
    is(in_app('.', sub ($app) {
        my $v = Visitor->new($app);
        $v->form('/login', email => 'ann@example.com', password => 'long enough');
        say $v->get('/users')->{status}, ' ', $v->rpc('list_users')->{status};
        system($role =~ s/you\@example\.com/ann\@example.com/r) == 0 or die 'the printed command failed';
        say $v->get('/users')->{status}, ' ', $v->rpc('list_users')->{status};
    }), "403 403\n200 200\n", 'and the printed way in works') or diag slurp("$ROOT/.app-err");
    like((lynp('make:crud', 'User', '--public', '--force'))[1], qr/^Everybody may open the page/m, '--public');
    unlike(slurp('ui/pages/users.lynp'), qr/^auth\(/m, 'opens it');

    # refusals write nothing
    my $before = tree('.');
    fails(qr/Unknown field type 'strin' for a\./, 'make:crud', 'Bad', '--fields=a:strin');
    fails(qr/no option --publik\. It has --fields, --virtual, --auth, --public, --force: see lynp help make:crud$/, 'make:crud', 'Bad', '--publik');
    fails(qr/only one of them/, 'make:crud', 'Bad', '--auth', '--public');
    fails(qr/^Usage: lynp make:crud/, 'make:crud');
    is(tree('.'), $before, 'nothing is written');

    # a migration that waits
    lynp('make:migration', 'create_teas');
    fails(qr/_create_teas\.pl makes the table 'teas': run `lynp migrate` first/, 'make:crud', 'Tea');
    is((lynp('make:crud', 'Tea', '--fields=title:string'))[0], 0, 'or with its fields named');
    is(scalar(() = glob 'database/migrations/*_create_teas*.pl'), 1, 'one migration');
    chdir $ROOT;

    # an app without a sign-in
    lynp('new', 'plain', '--minimal');
    like((lynp('make:crud', 'Tea', 'plain', '--fields=name:string'))[1], qr/Whoever is signed in may open the page and change its rows, and this app has no sign-in: add one .*--public --force\.$/m, 'says what is missing');
};

subtest 'migrations run in the order they were made' => sub {
    my $dir = "$ROOT/order";
    mkdir $dir;
    my $at = Time::Local::timegm_modern(59, 59, 23, 31, 11, 2026);
    is(Lyn::Db::NewMigration->stamp($dir, $at), '2026_12_31_235959', 'the time in UTC');
    spew("$dir/2026_12_31_235959_create_zebras.pl", '1');
    is(Lyn::Db::NewMigration->stamp($dir, $at), '2027_01_01_000000', 'a second later than the newest');
    spew("$dir/2030_01_01_000000_later.pl", '1');
    spew("$dir/$_", '1') for '0001_old.pl', 'notes.txt';
    is(Lyn::Db::NewMigration->stamp($dir, $at), '2030_01_01_000001', 'also than one of the future');
    spew("$dir/2099_99_99_999999_x.pl", '1');
    is(Lyn::Db::NewMigration->stamp($dir, $at), '2026_12_31_235959', 'what is no time counts as none');
    my @made = map { Lyn::Db::NewMigration->write("$ROOT/two", $_) } qw(create_zebras create_apples add_color_to_apples);
    is_deeply([ sort @made ], \@made, 'three in one second stay in order');
    like(slurp($made[2]), qr/\$schema->table\('apples', sub \(\$t\) \{ \$t->string\('color'\)->nullable; \}\);/, 'a column more');
};

subtest 'an app that migrates when it is served' => sub {
    plan skip_all => 'needs the sqlite3 tool' unless have_sqlite();
    my $dir = app_dir('lyn.json' => '{"database": "database/app.sqlite"}', 'ui/pages/index.lynp' => "sub Home() { return <p>1</p>; }\n",
        'app/boot.pl' => "use Lyn::Db;\nLyn::Db::Migrator->new->migrate(__FILE__ =~ s{app/boot\\.pl}{database/migrations}r);\nLyn::Db->table('notes')->count;\n1;\n");
    lynp('make:migration', 'create_notes', $dir);
    like((lynp('migrate:status', $dir))[1], qr/  pending  \S+_create_notes$/m, 'migrate:status runs nothing');
    like((lynp('migrate', $dir))[1], qr/\AMigrated: \S+_create_notes\n\z/, 'migrate says what it ran');
    like((lynp('migrate:rollback', $dir))[1], qr/\ARolled back: \S+_create_notes\n\z/, 'and rollback undoes it');
    like((lynp('migrate:status', $dir))[1], qr/pending/, 'which stays undone');
    is((lynp('check', $dir))[0], 0, 'an app loads as it did');
    like((lynp('migrate:status', $dir))[1], qr/batch 1/, 'and has migrated then');
};

subtest 'a folder without an app' => sub {
    mkdir "$ROOT/empty";
    chdir "$ROOT/empty" or die $!;
    fails(qr{^Error: There is no lyn\.json in \Q$ROOT\E/empty or above: \S+ new my-app makes an app$}, @$_)
        for map { [split / /] } 'check', 'serve', 'dev', 'build', 'cache', 'clear', 'list', 'migrate', 'migrate:status', 'migrate:rollback', 'make:page about', 'make:component Tag',
        'make:migration create_x', 'make:model Note', 'make:crud Note', 'ui:add --all', 'schedule:list', 'schedule:run', 'queue:work --once', 'queue:failed';
    is(tree('.'), '.', 'nothing is written');
    fails(qr/^Error: There is no folder none$/, 'check', 'none');
    chdir $ROOT;

    # inside an app, and an app from before lyn.json
    lynp('new', 'inside', '--minimal');
    chdir 'inside/ui/pages';
    like((lynp('check'))[1], qr/^OK: 3 source/, 'from a folder further down');
    chdir $ROOT;
    my $old = app_dir('ui/pages/index.lynp' => "sub Home() { return <p>1</p>; }\n");
    like((lynp('check', $old))[1], qr/^OK: 1 source/, 'without a lyn.json');
};

subtest 'options, help and lists' => sub {
    fails(qr/^Error: lynp has no command migrat\. It has new, serve, check, build, .*: see lynp help$/, 'migrat');
    fails(qr/^Error: lynp serve has no option --prot\. It has --port, --host, --split, --only: see lynp help serve$/, 'serve', '--prot=1');
    fails(qr/^Error: lynp serve has no option -x\./, 'serve', '-x');
    fails(qr/^Error: lynp check has no option --all\. It has/, 'check', '--all');
    fails(qr/^Error: lynp clear has no option --all: see/, 'clear', '--all');
    fails(qr/^Error: --port needs a value/, 'serve', '--port');
    fails(qr/^Error: --json takes no value/, 'check', '--json=1');
    fails(qr/^Error: lynp check: b is one argument too many\. Usage: lynp check \[folder\]$/, 'check', 'a', 'b');
    fails(qr/^Error: --format is text, json or github$/, 'check', 'minimal', '--format=xml');
    like((lynp('serve', '--help'))[1], qr/\AUsage: lynp serve \[folder\] \[--port=\.\.\.\]/, 'the help of a command');
    unlike((lynp('help', 'schedule:run'))[1], qr/studio/, "without Studio's own option");
    like((lynp('schedule:list', 'minimal'))[1], qr/\ANo scheduled tasks\.\n\z/, 'no tasks');
    like((lynp('queue:failed', 'minimal'))[1], qr/\ANo failed jobs\.\n\z/, 'no jobs');
    like((lynp('migrate:status', 'minimal'))[1], qr/\ANo migrations\.\n\z/, 'no migrations') if have_sqlite();
};

subtest 'make:page, make:component, ui:add --all' => sub {
    lynp('new', 'gen', '--minimal');
    chdir 'gen';
    like((lynp('make:page', 'about'))[1], qr{\ACreated \S+/ui/pages/about\.lynp\nIts address: /about\n\z}, 'a page');
    like((lynp('make:page', '/blog/[slug]/'))[1], qr{Its address: /blog/:slug\n}, 'with a value');
    like((lynp('make:page', '404-help.lynp'))[1], qr{/404-help\.lynp\n}, 'a name that begins with digits');
    fails(qr/^Error: Page already exists/, 'make:page', 'about');
    fails(qr/^Error: A page's path has letters/, 'make:page', $_) for '../x', 'a//b', '[1]', 'a b', '.env';
    like((lynp('make:component', 'PriceTag'))[1], qr{\ACreated \S+/ui/components/PriceTag\.lynp\nUse it: <PriceTag>}, 'a component');
    fails(qr/^Error: There is a component Counter already/, 'make:component', 'Counter');
    fails(qr/^Error: A component's name begins with a capital/, 'make:component', $_) for 'tag', '../Tag', 'A-b';
    is(scalar(() = (lynp('ui:add', '--all'))[1] =~ /^Added UI component/mg), 4, 'the whole kit');
    like((lynp('ui:add', '--all'))[1], qr/\A(?:Kept \w+, which is there already\n){4}\z/, 'once');
    like((lynp('ui:add', '--all', '--force'))[1], qr/\A(?:Added UI component: \S+\n){4}\z/, 'or again');
    is((lynp('check'))[0], 0, 'all of it is right') or diag slurp("$ROOT/.out");
    is(in_app('.', sub ($app) {
        say ask($app, GET => '/about')->{body} =~ m{<h1>About</h1>} ? 'about' : 'no page';
        say ask($app, GET => '/blog/a-post')->{body} =~ m{<p>a-post</p>} ? 'value' : 'no value';
    }), "about\nvalue\n", 'and works');
    chdir $ROOT;
};

subtest 'titles' => sub {
    my $title = sub ($json, $env) {
        my $dir = "$ROOT/Corner Shop";
        spew("$dir/lyn.json", $json);
        spew("$dir/.env", $env);
        spew("$dir/ui/pages/index.lynp", "sub Home() { return <p>1</p>; }\n");
        return in_app_dir($dir);
    };
    is($title->('{}', ''), 'Corner Shop', "the folder's name");
    is($title->('{}', "APP_NAME='From env'\n"), 'From env', "or .env's APP_NAME");
    is($title->('{"name": "A <b>"}', "APP_NAME=x\n"), 'A &lt;b&gt;', "or lyn.json's name");
};
sub in_app_dir ($dir) {
    spew("$dir/app.psgi", "use Lyn::Http::App; use Lyn::Env; Lyn::Env->load('.env'); Lyn::Http::App->from_dir('.')->to_psgi;\n");
    return in_app($dir, sub ($app) { print ask($app, GET => '/')->{body} =~ m{<title>(.*?)</title>} ? $1 : 'none' });
}

subtest 'the page of the guide works in a new app' => sub {
    plan skip_all => 'needs the sqlite3 tool' unless have_sqlite();
    for my $doc ('README.md', 'docs/getting-started.md') {
        my $text = slurp("$RealBin/../$doc");
        my ($page) = $text =~ /```perl\n# ui\/pages\/index\.lynp\n(.*?)```/s or do { fail("$doc has a first page"); next };
        for my $preset (qw(minimal default saas)) {
            my $app = 'guide-' . lc($doc =~ s/\W+/-/gr) . "-$preset";
            lynp('new', $app, "--preset=$preset");
            like($text, qr/^\Q$_\E$/m, "$doc says $_") for 'lynp make:model Note --migration', 'lynp migrate';
            is((lynp('make:model', 'Note', $app, '--migration'))[0], 0, 'its model');
            is((lynp('migrate', $app))[0], 0, 'its table');
            spew("$app/ui/pages/index.lynp", $page);
            is((lynp('check', $app))[0], 0, "$doc, $preset: it is right") or diag slurp("$ROOT/.out");
            is(in_app($app, sub ($psgi) {
                my $v = Visitor->new($psgi);
                say $v->get('/')->{status}, ' ', $v->rpc(save_note => 'Milk')->{status}, ' ', $v->rpc(save_note => 'x')->{status};
                say $v->get('/')->{body} =~ /<li[^>]*>Milk/ ? 'there' : 'missing';
            }), "200 200 422\nthere\n", 'and works') or diag slurp("$ROOT/.app-err");
        }
    }
};

subtest 'a built app runs in production' => sub {
    lynp('new', 'built', '--minimal');
    my $dev = sub ($env = '') { return (sh("$env '$^X' -I'$RealBin/../lib' -MLyn::Http::App -e 'print Lyn::Http::App->from_dir(\"built\")->config->dev'"))[1] };
    unlink 'built/.env';
    is($dev->(), 1, 'not before');
    like((lynp('build', 'built'))[1], qr/\ACached 3 compiled.*without LYN_ENV or APP_ENV it runs in production/s, 'build says so');
    is($dev->(), 0, 'without a word on where it runs');
    is($dev->('APP_ENV=development'), 1, 'unless it is told');
    is($dev->('PLACK_ENV=development'), 0, "(plackup's own default is no word)");
    spew('built/.env', "APP_ENV=development\n");
    is($dev->(), 1, 'also by its .env');
    { local $Lyn::Config::DEV_SERVER = 1; unlink 'built/.env'; Lyn::Config->load('built'); ok(!Lyn::Env->is_production, 'lynp serve is for developing') }
    Lyn::Env->built(0);

    # Moved with its cache
    rename 'built', 'moved' or die $!;
    spew('moved/ui/pages/index.lynp', "sub Home() { return <p>moved</p>; }\n");
    is(in_app_dir("$ROOT/moved") , 'Built', 'an app that was moved');
};

subtest 'serve starts, and says a port is taken before anything else' => sub {
    my $taken = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1) or die $!;
    my ($code, $out, $err) = lynp('serve', 'minimal', '--port', $taken->sockport);
    is($code, 1, 'a taken port');
    is($out, '', 'nothing is announced');
    like($err, qr/\AError: Port \d+ is already in use/, 'but the port');
};

done_testing;
