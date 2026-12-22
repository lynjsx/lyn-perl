use v5.34;
use strict;
use warnings;
use Test::More;
use FindBin qw($RealBin);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP qw(decode_json);

use Lyn::Testing::AppTester;
use Lyn::Http::App;

my $taskboard_dir = "$RealBin/../examples/taskboard";
my $t = Lyn::Testing::AppTester->from_dir($taskboard_dir);

# 1. Home page SSR + islands + SPA meta
$t->get('/')->assert_ok
  ->assert_see('TaskBoard')
  ->assert_see('data-pe-comp="TaskBoard"')
  ->assert_see('Ship .lynp JSX parser')
  ->assert_see('<meta name="lyn-navigation" content="spa">')
  ->assert_see('/_lyn/assets/lyn.js')
  ->assert_see('/_lyn/assets/blocks.js')
  ->assert_see('/_lyn/assets/live.js')
  ->assert_see('/_lyn/assets/call.js');

# 2. Static About page in production MPA mode ships 0 bytes of JS!
{
    my $prod_t = Lyn::Testing::AppTester->from_dir($taskboard_dir, dev => 0, navigation => 'mpa');
    $prod_t->get('/about')->assert_ok
           ->assert_see('About TaskBoard')
           ->assert_dont_see('data-lyn-runtime')
           ->assert_dont_see('/_lyn/assets/lyn.js');
}

# 3. Assets, Health, Static CSS
$t->get('/_lyn/health')->assert_ok->assert_json_path('framework', 'lyn-perl');
$t->get('/_lyn/assets/lyn.js')->assert_ok->assert_see('__lyn');
$t->get('/style.css')->assert_ok->assert_see('--accent');

# 4. Server RPC: create_task, validation 422, move_task, delete_task
$t->rpc('create_task', [ 'X' ])->assert_status(422)->assert_see('at least 2 characters');

$t->rpc('create_task', [ 'Verify Perl 5.34', 'high', 'Wall' ])->assert_ok;
my $created = $t->json_body->{result};
my ($new_task) = grep { $_->{title} eq 'Verify Perl 5.34' } @$created;
ok($new_task, 'create_task RPC persisted new task');
is($new_task->{col}, 'todo', 'New task starts in todo');

$t->rpc('move_task', [ $new_task->{id}, 'done' ])->assert_ok;
my $moved = $t->json_body->{result};
my ($moved_task) = grep { $_->{id} eq $new_task->{id} } @$moved;
is($moved_task->{col}, 'done', 'move_task RPC moved task to done');

$t->rpc('delete_task', [ $new_task->{id} ])->assert_ok;
my $after_del = $t->json_body->{result};
ok(!(grep { $_->{id} eq $new_task->{id} } @$after_del), 'delete_task RPC removed task');

# 5. Live Hub: signed SSR grants, ETag 304 + SSE stream
$t->get('/_lyn/live?channels=tasks&cursor=0')->assert_status(403);
$t->get('/')->assert_ok;
my @states = $t->body =~ m{<script type="application/json" data-pe-state="[^"]+">(.*?)</script>}sg;
my $grant;
for my $spec (map { values %{ decode_json($_)->{live} // {} } } @states) {
    $grant = $spec->{grant} if grep { $_ eq 'tasks' } @{ $spec->{channels} // [] };
}
ok($grant, 'SSR embeds a signed live grant for the tasks channel');
my $live_res = $t->get("/_lyn/live?channels=tasks&grants=$grant&cursor=0")->assert_ok;
my $live_json = $t->json_body;
ok($live_json->{cursor} >= 1, 'Live hub cursor incremented after mutations');
ok(@{ $live_json->{events} } >= 1, 'Live hub returned task mutation events');

my $etag = $live_res->header('ETag');
ok($etag, 'Live endpoint sets ETag');
$t->get("/_lyn/live?channels=tasks&grants=$grant&cursor=$live_json->{cursor}", headers => { 'If-None-Match' => $etag })
  ->assert_status(304);

my $sse = $t->get("/_lyn/live?channels=tasks&grants=$grant&cursor=0&stream=1")->assert_ok;
like($sse->header('Content-Type'), qr{text/event-stream}, 'SSE returns text/event-stream');
like($sse->body, qr/^event: batch\ndata: \{/m, 'SSE payload formatted cleanly');

# 6. JSON endpoint + Multipart Upload endpoint
$t->get('/api/stats')->assert_ok->assert_json_path('total', 4);

$t->post_multipart('/api/upload',
    files => [ {
        field        => 'file',
        filename     => 'sprint-plan.txt',
        content_type => 'text/plain',
        bytes        => 'Perl 5.34 + Lyn JSX',
    } ],
)->assert_ok
 ->assert_json_path('filename', 'sprint-plan.txt')
 ->assert_json_path('size', 19);

$t->get('/api/stats')->assert_ok->assert_json_path('uploads', 1);

# 7. Unified Lyn Studio UI & API endpoints
$t->get('/_lyn/studio')->assert_ok
  ->assert_see('<title>Lyn Studio')
  ->assert_see('data-tab="overview"')
  ->assert_see('data-tab="profiler"');
$t->get('/_lyn/studio/api/overview')->assert_ok->assert_json_path('framework.id', 'lyn-perl');
$t->get('/_lyn/studio/api/routes')->assert_ok->assert_see('move_task');
$t->get('/_lyn/studio/api/diagnostics')->assert_ok->assert_json_path('files', scalar keys %{ $t->app->project->files });
is_deeply($t->json_body->{problems}, [], 'the taskboard example has no problems');
$t->get('/_lyn/studio/api/profiler')->assert_ok->assert_see('/api/upload');
$t->post_json('/_lyn/studio/api/live/notify', { channel => 'tasks', payload => { test => 1 } })->assert_status(403);
$t->post_json('/_lyn/studio/api/live/notify', { channel => 'tasks', payload => { test => 1 } }, headers => { 'X-Lyn-Studio' => '1' })->assert_ok;

# 8. Auth, rate_limit, dynamic route [id].lynp, and custom not_found.lynp in temp app
{
    my $dir = tempdir(CLEANUP => 1);
    make_path("$dir/ui/pages/users");
    open my $fh1, '>', "$dir/ui/pages/users/[id].lynp" or die $!;
    print $fh1 <<'LYNP';
auth('admin');
rate_limit(max => 2, per => 60);
sub secret_op() {
    return { ok => 1 };
}

sub UserProfile($id = '0') {
    return <h1 onClick={sub { secret_op(); }}>User #{$id}</h1>;
}
LYNP
    close $fh1;

    open my $fh2, '>', "$dir/ui/pages/not_found.lynp" or die $!;
    print $fh2 'sub NotFound($path = "") { return <h1>Custom 404: {$path}</h1>; }' . "\n";
    close $fh2;

    my $st = Lyn::Testing::AppTester->from_dir($dir, dev => 0);
    $st->get('/users/42')->assert_ok->assert_see('User #42');
    $st->get('/missing-url')->assert_status(404)->assert_see('Custom 404: /missing-url');

    # Unauthenticated RPC -> 401
    $st->rpc('secret_op', [])->assert_status(401);
    # Authenticated RPC -> 200 twice, then 429 on 3rd call (rate_limit max => 2)
    $st->acting_as({ id => 1, role => 'admin' });
    $st->rpc('secret_op', [])->assert_ok->assert_json_path('result.ok', 1);
    $st->rpc('secret_op', [])->assert_ok;
    $st->rpc('secret_op', [])->assert_status(429);

    # Standard PSGI 1.1 coderef check
    my $psgi = $st->app->to_psgi;
    is(ref($psgi), 'CODE', 'to_psgi returns PSGI coderef');
    my $raw = $psgi->({ REQUEST_METHOD => 'GET', PATH_INFO => '/users/7', QUERY_STRING => '' });
    is($raw->[0], 200, 'PSGI status 200');
    like($raw->[2][0], qr/User #7/, 'PSGI body rendered');
}

done_testing;
