use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use File::Temp qw(tempdir);
use Time::Local qw(timelocal);

use Lyn;
use Lyn::Runtime::LiveHub;
use Lyn::Testing::AppTester;

# 1. Lyn::Env
{
    my $dir = tempdir(CLEANUP => 1);
    open my $fh, '>', "$dir/.env" or die $!;
    print $fh <<'ENV';
# comment
LYN_PERL_TEST_STR="hello perl"
export LYN_PERL_TEST_INT=42
LYN_PERL_TEST_BOOL=true
ENV
    close $fh;

    my $loaded = Lyn::Env->load("$dir/.env", overwrite => 1);
    is($loaded->{LYN_PERL_TEST_STR}, 'hello perl', 'Env->load parses quoted string');
    is(Lyn::Env->get('LYN_PERL_TEST_STR'), 'hello perl', 'Env->get returns value');
    is(Lyn::Env->int('LYN_PERL_TEST_INT'), 42, 'Env->int parses integer');
    is(Lyn::Env->bool('LYN_PERL_TEST_BOOL'), 1, 'Env->bool parses true');
    eval { Lyn::Env->require_key('LYN_MISSING_KEY_XYZ_999') };
    like($@, qr/missing/i, 'Env->require_key dies when missing');
    delete @ENV{qw(LYN_PERL_TEST_STR LYN_PERL_TEST_INT LYN_PERL_TEST_BOOL)};
}

# 2. Lyn::Db (lazy register, SQLite3 CLI, Migrator, Query Builder, Model + LiveHub)
{
    my $dir = tempdir(CLEANUP => 1);
    my $db_path = "$dir/app.sqlite3";
    my $connected = 0;
    Lyn::Db->reset;
    Lyn::Db->register(sub {
        $connected = 1;
        return Lyn::Db->connect($db_path, wal => 1);
    });
    is($connected, 0, 'Db->register is lazy until first query');

    my $mig = Lyn::Db::Migrator->new;
    my $ran = $mig->run([
        ['001_tasks', 'CREATE TABLE tasks (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, col TEXT NOT NULL, priority TEXT NOT NULL);'],
    ]);
    is($connected, 1, 'First query activates lazy connection');
    is_deeply($ran, ['001_tasks'], 'Migrator ran 001_tasks');
    is_deeply($mig->run([['001_tasks', 'SELECT 1;']]), [], 'Migrator is idempotent');

    {
        package TestTaskModel;
        our @ISA = ('Lyn::Db::Model');
        sub table_name   { 'tasks' }
        sub live_channel { 'tasks' }
        sub fillable     { qw(title col priority) }
    }

    my $before = Lyn::Runtime::LiveHub->global->cursor;
    my $t1 = TestTaskModel->create({ title => 'Alpha', col => 'todo',  priority => 'high' });
    my $t2 = TestTaskModel->create({ title => 'Beta',  col => 'doing', priority => 'low' });
    is($t1->{title}, 'Alpha', 'Model->create inserts & fetches row');
    ok(Lyn::Runtime::LiveHub->global->cursor >= $before + 2, 'Model mutations auto-notify LiveHub');

    my $high = Lyn::Db->table('tasks')->where('priority', 'high')->where('col', 'IN', ['todo', 'doing'])->order_by('id', 'DESC')->get;
    is(scalar(@$high), 1, 'Query->where + IN + order_by filters cleanly');
    is(Lyn::Db->table('tasks')->count, 2, 'Query->count returns 2');
    is(Lyn::Db->table('tasks')->where('id', $t2->{id})->exists_any, 1, 'Query->exists_any true');

    my $upd = TestTaskModel->update_by_id($t1->{id}, { col => 'done' });
    is($upd->{col}, 'done', 'Model->update_by_id updated column');

    TestTaskModel->destroy($t2->{id});
    is(Lyn::Db->table('tasks')->count, 1, 'Model->destroy deleted row');
}

# 3. Lyn::Cache (MemoryStore + FileStore)
{
    Lyn::Cache->reset;
    Lyn::Cache->put('k1', { a => 1 }, ttl => 60);
    is_deeply(Lyn::Cache->get('k1'), { a => 1 }, 'Cache MemoryStore put/get');
    is(Lyn::Cache->remember('k2', sub { 10 }, ttl => 60), 10, 'Cache remember computes');
    is(Lyn::Cache->remember('k2', sub { 99 }, ttl => 60), 10, 'Cache remember hits');
    is(Lyn::Cache->increment('hits', 3), 3, 'Cache increment by 3');
    is(Lyn::Cache->increment('hits'), 4, 'Cache increment by 1');
    Lyn::Cache->forget('k1');
    is(Lyn::Cache->get('k1'), undef, 'Cache forget deletes key');

    my $dir = tempdir(CLEANUP => 1);
    my $fs = Lyn::Cache::FileStore->new($dir);
    $fs->put('fk', [1, 2, 3], ttl => 60);
    is_deeply($fs->get('fk'), [1, 2, 3], 'Cache FileStore persists JSON');
    $fs->flush;
    is($fs->get('fk'), undef, 'Cache FileStore flush clears');
}

# 4. Lyn::Queue (durable directory, live progress, retries, failed_jobs)
{
    my $dir = tempdir(CLEANUP => 1);
    Lyn::Queue->use_directory($dir);
    Lyn::Queue->define('import_job', sub ($payload, $job) {
        $job->progress(50, 'Halfway');
        return { count => scalar(@{ $payload->{rows} }) };
    }, max_attempts => 2);
    Lyn::Queue->define('flaky_job', sub ($payload, $job) {
        die "boom\n";
    }, max_attempts => 1);

    my $jid = Lyn::Queue->dispatch('import_job', { rows => [1, 2, 3] });
    is(Lyn::Queue->progress($jid)->{status}, 'queued', 'Dispatched job starts queued');

    my $fid = Lyn::Queue->dispatch('flaky_job', {});
    my $ran = Lyn::Queue->work_all;
    is(scalar(@$ran), 2, 'work_all processed both jobs');

    my $done = Lyn::Queue->progress($jid);
    is($done->{status}, 'completed', 'Job completed cleanly');
    is($done->{percent}, 100, 'Job reached 100%');
    is($done->{result}{count}, 3, 'Job result recorded');

    my $failed = Lyn::Queue->progress($fid);
    is($failed->{status}, 'failed', 'Exhausted job moved to failed');
    is(scalar(@{ Lyn::Queue->failed_jobs }), 1, 'failed_jobs reports 1');

    my $reloaded = Lyn::Queue::Manager->new(storage_dir => $dir);
    is($reloaded->progress($jid)->{status}, 'completed', 'Durable queue reloads jobs from disk');
}

# 5. Lyn::Schedule
{
    Lyn::Schedule->reset;
    my @hit;
    Lyn::Schedule->every_minute('m1', sub { push @hit, 'm1' });
    Lyn::Schedule->daily_at('d1', '02:30', sub { push @hit, 'd1' });
    Lyn::Schedule->cron('c5', '*/5 * * * *', sub { push @hit, 'c5' });

    my $t1 = timelocal(0, 30, 2, 16, 11, 2026);
    is_deeply(Lyn::Schedule->run_due($t1), ['m1', 'd1', 'c5'], 'Schedule runs all due cron tasks');

    my $t2 = timelocal(0, 31, 2, 16, 11, 2026);
    is_deeply(Lyn::Schedule->run_due($t2), ['m1'], 'Schedule skips non-due tasks');
}

# 6. Lyn::Storage (LocalDisk + AWS SigV4 S3Disk)
{
    my $dir = tempdir(CLEANUP => 1);
    my $disk = Lyn::Storage::LocalDisk->new(root => $dir, public_prefix => '/uploads');
    Lyn::Storage->register('local', $disk);
    $disk->put('docs/a.txt', 'hello perl');
    is($disk->exists_key('docs/a.txt'), 1, 'LocalDisk exists');
    is($disk->get('docs/a.txt'), 'hello perl', 'LocalDisk get');
    is_deeply($disk->list('docs'), ['docs/a.txt'], 'LocalDisk list');
    is($disk->url('docs/a.txt'), '/uploads/docs/a.txt', 'LocalDisk url');
    eval { $disk->get('../etc/passwd') };
    like($@, qr/traversal/i, 'LocalDisk blocks path traversal');
    $disk->delete_key('docs/a.txt');
    is($disk->exists_key('docs/a.txt'), 0, 'LocalDisk delete');

    my $s3 = Lyn::Storage::S3Disk->new(
        bucket     => 'demo-bucket',
        region     => 'auto',
        endpoint   => 'https://acct.r2.cloudflarestorage.com/demo-bucket',
        access_key => 'AKIAEXAMPLE',
        secret_key => 'SECRETEXAMPLE',
    );
    my $url = $s3->signed_url('folder/report.pdf', method => 'GET', expires => 600, now => 1797379200);
    like($url, qr/X-Amz-Algorithm=AWS4-HMAC-SHA256/, 'S3Disk SigV4 algorithm present');
    like($url, qr/X-Amz-Signature=[0-9a-f]{64}/, 'S3Disk SigV4 64-hex signature generated');
}

# 7. Lyn::Mail
{
    my $arr = Lyn::Mail::ArrayDriver->new;
    Lyn::Mail->use_driver($arr);
    Lyn::Mail->default_from('team@lynjsx.com');
    Lyn::Mail->deliver(to => 'ada@example.com', subject => 'Hello', text => 'World');
    is(scalar(@{ $arr->sent }), 1, 'Mail ArrayDriver captured message');
    is($arr->sent->[0]{from}, 'team@lynjsx.com', 'Mail used default_from');

    my $log_buf = '';
    open my $lfh, '>', \$log_buf;
    Lyn::Mail::LogDriver->new(fh => $lfh)->deliver($arr->sent->[0]);
    like($log_buf, qr/ada\@example\.com/, 'Mail LogDriver logged recipient');
}

# 8. Lyn::Auth, Lyn::Events, Lyn::Service, Middleware + Studio Queue API
{
    Lyn::Auth->secret('perl-super-secret');
    my $h = Lyn::Auth->hash_password('hunter2', iterations => 2_000);
    like($h, qr/\Apbkdf2\$2000\$[0-9a-f]{32}\$(?!0{64})[0-9a-f]{64}\z/, 'PBKDF2 produces non-zero 64-hex derived key');
    is(Lyn::Auth->verify_password('hunter2', $h), 1, 'PBKDF2 verifies matching password');
    is(Lyn::Auth->verify_password('wrong', $h), 0, 'PBKDF2 rejects wrong password');

    my $tok = Lyn::Auth->encode_session({ id => 7, role => 'admin' }, ttl => 300);
    my $dec = Lyn::Auth->decode_session($tok);
    is($dec->{id}, 7, 'Signed session decoded id');
    is(Lyn::Auth->decode_session($tok . 'x'), undef, 'Tampered session rejected');

    my $csrf = Lyn::Auth->generate_csrf_token;
    is(Lyn::Auth->verify_csrf($csrf, $csrf), 1, 'CSRF verifies matching token');
    is(Lyn::Auth->verify_csrf($csrf, 'bad'), 0, 'CSRF rejects bad token');

    my $pkce = Lyn::Auth->pkce_pair;
    my $oauth = Lyn::Auth->oauth_authorize_url(
        endpoint       => 'https://accounts.google.com/o/oauth2/v2/auth',
        client_id      => 'cid',
        redirect_uri   => 'https://app.test/cb',
        code_challenge => $pkce->{challenge},
    );
    like($oauth, qr/code_challenge_method=S256/, 'OAuth 2.0 PKCE URL built cleanly');

    my @seen;
    Lyn::Events->reset;
    Lyn::Events->on('order.paid', sub ($p) { push @seen, $p->{id} });
    Lyn::Events->once('order.paid', sub ($p) { push @seen, "once:$p->{id}" });
    Lyn::Events->emit('order.paid', { id => 1 });
    Lyn::Events->emit('order.paid', { id => 2 });
    is_deeply(\@seen, [1, 'once:1', 2], 'Events on/once/emit works');

    my $sig = Lyn::Service->sign('{"fn":"ping"}', 'svc-secret');
    is(Lyn::Service->verify_signature('{"fn":"ping"}', $sig, 'svc-secret'), 1, 'Service HMAC signature verified');
    is(Lyn::Service->verify_signature('{"fn":"ping"}', 'deadbeef', 'svc-secret'), 0, 'Service bad signature rejected');

    # Middleware + Studio Queue API check
    my $t = Lyn::Testing::AppTester->from_dir('examples/taskboard');
    $t->app->use(sub ($req, $next) {
        my $res = $next->($req);
        $res->headers->{'X-Custom-Mw'} = 'yes';
        return $res;
    });
    $t->get('/_lyn/studio/api/queue')->assert_ok->assert_json_path('stats.failed', 1);
    is_deeply([ map { "$_->{status} $_->{progress}" } @{ $t->json_body->{progress} } ], ['completed 100'], 'the job that reported its progress is listed');
    is($t->header('X-Custom-Mw'), 'yes', 'App->use middleware executed');
}

done_testing;
