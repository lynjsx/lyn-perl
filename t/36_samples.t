use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use JSON::PP ();
use LynTest::App qw(app_dir spew slurp ask studio admin json have_sqlite quietly);

use Lyn::Admin;
use Lyn::AdminPanel;
use Lyn::Auth;
use Lyn::Cache;
use Lyn::Db;
use Lyn::Dev::PortInfo;
use Lyn::Env;
use Lyn::Queue;
use Lyn::Service;

# Every piece of code that Studio and the Admin Console show (their texts, and the console's Docs) compiles, and what can
# be run is run: a sample that doesn't work costs its reader more than none.
plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_ADMIN_HOSTS LYN_ADMIN_PASSWORD LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_EMAIL)};
$ENV{LYN_APP_SECRET} = 'samples-test-secret-0123456789abcdef';

sub text_of ($html) {
    my $t = $html =~ s/<[^>]+>//gr;
    my %char = (lt => '<', gt => '>', quot => '"', '#39' => "'", '#039' => "'", amp => '&', mdash => "\x{2014}", hellip => "\x{2026}", rarr => "\x{2192}", rarrw => '', bull => '', nbsp => ' ');
    return $t =~ s/&(#?\w+);/$char{$1} \/\/ die "unknown entity $1"/ger;
}

my %SECTIONS = map { $_->{id} => $_ } @{ Lyn::Dev::PortInfo->admin_docs->{sections} };
my %CODE = map { my $id = $_; $id => [ map { text_of($_) } $SECTIONS{$id}{html} =~ m{<pre[^>]*>(.*?)</pre>}gs ] } keys %SECTIONS;

sub reset_all () {
    Lyn::Auth->reset; Lyn::Db->reset; Lyn::Env->reset_loaded; Lyn::Admin->reset; Lyn::Queue->reset; Lyn::Cache->reset; Lyn::AdminPanel->reset_rate_limits;
}

# An app with these files compiles
my %RUN;
sub compiles ($what, %files) {
    $RUN{$what} = 1;
    reset_all();
    my $dir = app_dir('lyn.json' => '{"name": "A", "database": "a.sqlite"}', %files);
    my $check;
    my (undef, undef, $warned) = quietly(sub { $check = Lyn::Project->new(Lyn::Config->load($dir))->check_all });
    is_deeply([ map { "$_->{file}:$_->{line}: $_->{message}" } @{ $check->{diagnostics} } ], [], "$what compiles");
    is($warned, '', "$what: without a warning") if length $warned;
    return $dir;
}

# Perl of app/boot.pl or app.psgi runs, given an app
sub runs ($what, $code) {
    $RUN{$what} = 1;
    reset_all();
    my $dir = app_dir('ui/pages/index.lynp' => "sub Home() { return <p>Hi</p>; }\n");
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    my $file = spew("$dir/sample.pl", "use v5.34;\nuse strict;\nuse warnings;\nuse utf8;\nuse feature 'signatures';\nno warnings 'experimental::signatures';\nsub (\$app) {\n$code\n;return \$app }\n");
    my $sub = do $file;
    is(ref $sub, 'CODE', "$what compiles") or return diag $@ || $!;
    my $got;
    my (undef, undef, $warned) = quietly(sub { $got = eval { $sub->($app) } });
    is($@, '', "$what runs");
    is($warned, '', "$what: without a warning");
    return $got;
}

subtest 'the docs of the Admin Console' => sub {
    is_deeply([ sort keys %SECTIONS ], [ sort qw(quickstart discovery attributes groups types fields csv rbac security) ], 'its nine sections');
    is(scalar(grep { !length($_->{html}) || !length($_->{title} // $_->{label} // 'x') } values %SECTIONS), 0, 'each with text');
    my $all = join ' ', map { $_->{html} } values %SECTIONS;
    ok($all !~ /(__(?!FILE)[A-Z_]+__|\bPHP\b|\.php\b|bootstrap\.|#\[)/, "nothing of another port's") or diag $1;
    my $page = slurp("$RealBin/../lib/Lyn/Dev/ui/admin.html");
    my ($icons) = $page =~ /const ICONS = \{(.*?)\n\};/s or fail('the icons of the page');
    my %tokens = map { $_ => 1 } $all =~ /\{\{(.*?)\}\}/g;
    is_deeply([ grep { !/\A(?:copy|prefix|rpcPath|mode|count:(?:total|endpoints|groups|rpcsAll)|widget:discoveryRows)\z/ && !(/\Aicon:([a-z-]+):[0-9]+\z/ && $icons =~ /(?:^|[\s{,'"])\Q$1\E['"]?\s*:/m) } sort keys %tokens ], [], 'only marks that the page knows');

    runs('quickstart 1', $CODE{quickstart}[0]);
    is_deeply([ map { $_->{name} } sort { $a->{order} <=> $b->{order} } values %{ Lyn::Admin->groups } ], [qw(Dashboard Users Operations)], 'and makes its groups');
    compiles('quickstart 2', 'ui/api/admin.lynp' => $CODE{quickstart}[1]);
    my ($hidden, $explicit, $every) = split /^(?=# [23]\. )/m, $CODE{discovery}[0];
    compiles('discovery 1', 'ui/api/admin.lynp' => $hidden);
    ok(runs('discovery 1b', $explicit), 'explicit');
    ok(runs('discovery 1c', $every), 'everything');
    runs('attributes 1', $CODE{attributes}[0]);
    is_deeply(Lyn::Admin->registered->{flush_app_cache}{handler}->('routes', 1), { tag => 'routes', dryRun => JSON::PP::true, flushedKeys => 0 }, 'and its action answers');
    runs('groups 1', $CODE{groups}[0]);
    is(scalar keys %{ Lyn::Admin->groups }, 4, 'and makes its groups');
    compiles("types " . ($_ + 1), 'ui/api/admin.lynp' => "admin(group => 'A', type => 'stats');\nsub answer() {\n$CODE{types}[$_]\n}\n") for 0 .. 2;
    compiles('types 4', 'ui/api/admin.lynp' => $CODE{types}[3]);
    compiles('fields 1', 'ui/api/admin.lynp' => $CODE{fields}[0]);
    compiles('csv 1', 'ui/api/admin.lynp' => $CODE{csv}[0]);
    compiles('rbac 1', 'ui/pages/index.lynp' => "sub delete_task(\$id) { return \$id; }\nsub Home(\$task = {}, \$project_id = 1) {\n    return (\n        <main>\n" . ($CODE{rbac}[0] =~ s/^# (.*)$/<!-- $1 -->/gmr) . "\n        </main>\n    );\n}\n",
        'ui/components/SprintAnalyticsCard.lynp' => "sub SprintAnalyticsCard(\$projectId = 1) { return <p>{\$projectId}</p>; }\n");
    compiles('rbac 2', 'ui/api/ops.lynp' => $CODE{rbac}[1]);
    compiles('rbac 3', 'ui/components/TaskHeader.lynp' => $CODE{rbac}[2] . "\nsub open_create() { return 1; }\nsub open_columns() { return 1; }\n");
    {
        my @options = split /^(?=# Option \d)/m, $CODE{security}[0];
        is(scalar @options, 5, 'four ways to say who may come in');
        no warnings 'once';
        local *MyApp::Auth::verify_admin = sub ($class, $email, $pw) { return $pw eq 'pw' ? { id => 1, name => $email, role => 'admin' } : undef };
        ok(runs('security 1', join "\n", grep { !/\bmy \$app\b|from_dir/ } split /\n/, $options[0]), 'its first lines');
        for my $n (1 .. 4) { ok(runs("security 1, option $n", $options[$n]), "option $n") }
        my $app = runs('security 1, option 3', $options[3]);
        my $res = ask($app, 'POST', '/internal/admin/api/login', headers => { 'X-Lyn-Admin' => 1 }, body => '{"email": "a@example.com", "password": "pw"}');
        is($res->{status}, 200, 'the third signs in') or diag $res->{body};
    }
    my $shown = 0;
    $shown += @$_ for values %CODE;
    is(scalar(map { /\A(?:quickstart|discovery|attributes|groups|types|fields|csv|rbac|security) \d+\z/ ? $_ : () } keys %RUN), $shown, "all $shown pieces of code were tried");

    # The texts say how to make a password's hash: that command, and its answer
    my $hash = do {
        my ($command) = $CODE{security}[0] =~ /(perl -MLyn::Auth -e '[^']+')/ or fail('the command for a hash');
        qx("$^X" "-I$RealBin/../lib" ${\ ($command =~ s/\Aperl //r)} "a secret");
    };
    ok(Lyn::Auth->verify_password('a secret', $hash =~ s/\s+\z//r), 'makes a hash that signs in') or diag $hash;
};

subtest 'the docs, used' => sub {
    # One app with the samples that make up a console, called as its page calls them
    reset_all();
    my $dir = app_dir('lyn.json' => '{"name": "A", "database": "a.sqlite"}', 'ui/api/admin.lynp' => $CODE{quickstart}[1], 'ui/api/events.lynp' => $CODE{types}[3], 'ui/api/roles.lynp' => $CODE{fields}[0], 'ui/api/import.lynp' => $CODE{csv}[0]);
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    my $schema = Lyn::Db::Schema->new;
    $schema->create('users', sub ($t) { $t->id; $t->string('name'); $t->string('email')->unique; $t->string('role') });
    $schema->create('orders', sub ($t) { $t->id; $t->string('status') });
    $schema->create('events', sub ($t) { $t->id; $t->integer('created_at') });
    Lyn::Db->table('users')->insert({ name => 'Maya', email => 'maya@example.com', role => 'admin' });
    Lyn::Db->table('orders')->insert({ status => $_ }) for qw(open open paid);
    Lyn::Db->table('events')->insert({ created_at => $_ }) for 5, time;
    my (undef, undef, $res) = admin($app, 'dev-login', { id => 1 });
    my %as = (headers => { Cookie => $res->{headers}{'set-cookie'} =~ s/;.*//sr });
    my $call = sub ($id, $args = {}) { my ($status, $data) = admin($app, 'invoke', { id => $id, args => $args }, %as); return $status == 200 ? $data->{result} : { status => $status, error => $data->{error}, errors => $data->{errors} } };

    is_deeply($call->('endpoint:GET:/api/admin/kpis'), { healthy => JSON::PP::true, users => 1, openOrders => 2 }, 'figures');
    my $made = $call->('admin_rpc:create_admin_user', { name => ' Sam ', email => 'SAM@example.com' });
    is_deeply($made, { id => 2, name => 'Sam', email => 'sam@example.com', role => 'member' }, 'a form') or diag explain $made;
    is($call->('admin_rpc:create_admin_user', { name => 'S', email => 'no' })->{status}, 422, 'with its rules');
    is_deeply([ map { $_->{name} } @{ $call->('endpoint:GET:/api/admin/users', { role => '', search => 'sa' })->{items} } ], ['Sam'], 'a table');
    is_deeply($call->('admin_rpc:admin_prune_events', { older_than_seconds => 60 }), { ok => JSON::PP::true, pruned => 1 }, 'an action') or diag explain $call->('admin_rpc:admin_prune_events', { older_than_seconds => 60 });
    is(Lyn::Db->table('events')->count, 1, 'did what it says');

    # The import: quotes, a byte order mark, CRLF, and rows that are wrong
    my $csv = "\xEF\xBB\xBFName,Email,Role\r\n\"Lin, \"\"M\"\"\",lin\@example.com,lead\r\nBo,nope,\r\n\"\xD0\x98\xD1\x8F\",IYA\@example.com,\r\nMaya,maya\@example.com,member\r\n\r\n";
    my $send = sub ($dry) {
        my $body = "--b\r\nContent-Disposition: form-data; name=\"dry_run\"\r\n\r\n$dry\r\n--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"m.csv\"\r\nContent-Type: text/csv\r\n\r\n$csv\r\n--b--\r\n";
        return ask($app, 'POST', '/api/admin/users/import', body => $body, type => 'multipart/form-data; boundary=b', headers => { 'Sec-Fetch-Site' => 'same-origin', %{ $as{headers} } });
    };
    my $dry = json($send->(1));
    is_deeply([ @$dry{qw(dryRun totalRows imported skipped)} ], [ JSON::PP::true, 4, 2, 2 ], 'a dry run of the import') or diag explain $dry;
    is(Lyn::Db->table('users')->count, 2, 'saves nothing');
    my $done = json($send->(0));
    is_deeply([ map { [ @$_{qw(row name email role)} ] } @{ $done->{created} } ], [ [ 2, 'Lin, "M"', 'lin@example.com', 'lead' ], [ 4, 'Ия', 'iya@example.com', 'member' ] ], 'the import') or diag explain $done;
    is_deeply([ map { "$_->{row}: $_->{reason}" } @{ $done->{errors} } ], [ '3: Invalid name or email', '5: Email already exists' ], 'and what it left out');
    is(Lyn::Db->table('users')->count, 4, 'saves');
};

subtest "the console's texts" => sub {
    my $t = Lyn::Dev::PortInfo->admin_text;
    compiles('emptyCode', 'ui/api/admin.lynp' => $t->{emptyCode} =~ s/\.\.\./return { items => [] };/gr);
    # The page fills these in (admin.html's groupSnippet)
    my $json = sub ($text) { JSON::PP->new->allow_nonref->encode($text) };
    my %values = (name => 'Team', nameJson => $json->('Team "A" </script> ü'), iconJson => $json->('users'), order => 30, descriptionJson => $json->("Who's in\n\\o/"), nextOrder => 70, slug => 'team-a', slugIdent => 'team_a');
    my $code = $t->{groupSnippet} =~ s/\{(\w+)\}/exists $values{$1} ? $values{$1} : "{$1}"/ger;
    unlike($code, qr/\{(?:name|slug|icon|order|desc)\w*\}/, 'every value is filled in');
    my ($boot, $lynp) = split /\n\n/, $code, 2;
    runs('groupSnippet, app/boot.pl', $boot);
    is_deeply([ @{ (values %{ Lyn::Admin->groups })[0] }{qw(name icon order description)} ], [ 'Team "A" </script> ü', 'users', 30, "Who's in\n\\o/" ], 'means the group it was made from');
    compiles('groupSnippet, .lynp', 'ui/api/admin.lynp' => $lynp);
    compiles('rbacNoPermissions', 'ui/pages/index.lynp' => "sub Home() { return <main>" . (text_of($t->{rbacNoPermissions}) =~ /(<div permission="key">)/)[0] . "{isAllowed('key') ? 'a' : 'b'}</div></main>; }\n");
};

subtest "Studio's texts" => sub {
    my $t = Lyn::Dev::PortInfo->studio_text;
    my %code = map { my $key = $_; $key => [ map { text_of($_) } $t->{$key} =~ m{<code>(.*?)</code>}gs ] } keys %$t;
    runs('cacheEmpty', $code{cacheEmpty}[0] =~ s/\Q...\E/return 5;/r . ';');
    is(Lyn::Cache->get('key'), 5, 'keeps it');
    runs('servicesEmpty', $code{servicesEmpty}[0] =~ s/\Q...\E/127.0.0.1:9/r . ';');
    is_deeply([ map { $_->{name} } @{ Lyn::Service->services } ], ['billing'], 'registers it');
    runs('middlewareEmpty', $code{middlewareEmpty}[0] =~ s/\Q...\E/return \$next->(\$req);/r . ';');
    runs('queueEmpty', "Lyn::Queue->define('job_name', sub (\$payload, \$job) { my (\$percent, \$message) = (50, 'half'); " . $code{queueProgressEmpty}[0] . "; return 1 });\n" . $code{queueEmpty}[0] =~ s/\Q...\E/n => 1/r . ";\nLyn::Queue->work_all;");
    is(Lyn::Queue->stats->{completed}, 1, 'a job is sent, reports and ends');
    my ($setting) = grep { /\A"database"/ } @{ $code{dbNotConnected} };
    is_deeply(JSON::PP->new->decode("{$setting}"), { database => 'database/app.sqlite' }, 'the setting for a database');
    my ($connect) = grep { /connect/ } @{ $code{dbNotConnected} };
    my $file = app_dir() . '/database/app.sqlite';
    spew($file, '');
    runs('dbNotConnected', $connect =~ s/'database\/app\.sqlite'/'$file'/r . ';');
    ok(Lyn::Db->has_connection, 'and the call that connects one');
    runs('accountsEmpty', $code{accountsEmpty}[-1] =~ s/\Q...\E/return [{ id => 1, name => 'A' }];/r . ';');
    is(scalar @{ Lyn::Auth->impersonatable_accounts }, 1, 'accounts of ones own');
    compiles('crudAuthLabel', 'ui/pages/index.lynp' => "$code{crudAuthLabel}[0]\nsub Home() { return <p>x</p>; }\n");
    my $bundle = JSON::PP->new->decode($t->{bundlePlaceholder});
    compiles('bundlePlaceholder', 'ui/components/MyCard.lynp' => $bundle->{source} =~ s/\Q...\E/return <p>{\$title}<\/p>;/r);
    my ($status, $why) = studio(Lyn::Http::App->from_dir(app_dir('ui/pages/index.lynp' => "sub Home() { return <p>x</p>; }\n"), dev => 1), 'ui/install', { bundle => JSON::PP->new->encode({ %$bundle, source => "sub MyCard(\$title) { return <p>{\$title}</p>; }" }) });
    is($status, 200, 'a bundle like the one shown installs') or diag $why->{error};
};

reset_all();
done_testing;
