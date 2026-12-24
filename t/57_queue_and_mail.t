use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use File::Temp qw(tempdir);
use IO::Socket::INET;
use LynTest::App qw(app_dir studio);
use Lyn::Cache;
use Lyn::Errors;
use Lyn::Http::App;
use Lyn::Mail;
use Lyn::Queue;

# What isn't there, or isn't sent, is said
subtest 'a queue whose folder is closed' => sub {
    plan skip_all => 'this user may read and write everywhere' if $> == 0;
    my $dir = tempdir(CLEANUP => 1) . '/queue';
    my $queue = Lyn::Queue::Manager->new(storage_dir => $dir);
    $queue->define('work', sub { return 1 });
    my $first = $queue->dispatch('work');
    chmod 0500, $dir;
    for my $how ({}, { unique => 'one' }) {
        ok(!eval { $queue->dispatch('work', {}, %$how); 1 }, 'a job that can\'t be written');
        like($@, qr/\AQueue (?:persist|lock) failed: Permission denied/, 'is an error');
    }
    is_deeply($queue->{order}, [$first], 'and no job');
    is_deeply([ map { $_->{id} } @{ $queue->jobs(50) } ], [$first], 'in the list neither');
    is($queue->counts->{pending}, 1, 'nor counted');
    chmod 0000, $dir;
    ok(!eval { $queue->counts; 1 }, 'a folder that can\'t be read');
    like($@, qr/\ACan't read the queue's folder \S+: Permission denied\n\z/, 'is no empty queue');
    ok(!eval { Lyn::Queue::Manager->new(storage_dir => $dir); 1 }, 'nor for an app that starts');
    chmod 0700, $dir;
    is($queue->work_next->{id}, $first, 'then it goes on');
    unlink glob "$dir/{*,.lock}";
    rmdir $dir or die $!;
    is($queue->counts->{pending}, 0, 'one that is gone has nothing');
};

subtest 'who gets a mail' => sub {
    my $driver = Lyn::Mail->use_driver(Lyn::Mail::ArrayDriver->new);
    my $copies = sub (%opts) {
        my $msg = Lyn::Mail->deliver(to => 'a@example.com', subject => 'x', text => 'y', %opts);
        return join '|', map { join ',', Lyn::Mail::_copies($msg, $_) } 'cc', 'bcc';
    };
    is($copies->(), '|', 'nobody else');
    is($copies->(cc => 'b@example.com', bcc => [ 'c@example.com', 'd@example.com' ]), 'b@example.com|c@example.com,d@example.com', 'cc and bcc');
    my $headers = { Cc => 'e@example.com', 'Reply-To' => 'f@example.com' };
    is($copies->(cc => 'b@example.com', headers => $headers), 'e@example.com,b@example.com|', 'with those of the headers');
    is_deeply($headers, { Cc => 'e@example.com', 'Reply-To' => 'f@example.com' }, "the caller's hash stays as it is");

    my $project = Lyn::Http::App->from_dir(app_dir('ui/emails/hello.lynp' => "sub Hello(\$name) { return <p>Hi {\$name}</p>; }\n"))->project;
    my $sent = Lyn::Mail->deliver_component(project => $project, component => 'Hello', props => { name => 'Ann' }, to => 'a@example.com', bcc => 'b@example.com', subject => 'Hi', headers => { 'Reply-To' => 'c@example.com' });
    like($sent->{html}, qr/<p[^>]*>Hi (?:<!--.*?-->)?Ann/, 'a component as mail');
    is_deeply($sent->{headers}, { 'Reply-To' => 'c@example.com', Bcc => ['b@example.com'] }, 'with everything else deliver() takes');
    ok(!exists $sent->{props}, 'and nothing else');
    Lyn::Mail->reset;
};

subtest 'a server that refuses the connection' => sub {
    # (a port that was free a moment ago)
    my $port = do { my $s = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1) or die $!; $s->sockport };
    ok(!eval { Lyn::Mail::SmtpDriver->new(port => $port)->deliver({ to => 'a@example.com', from => 'b@example.com', text => 'x' }); 1 }, 'mail');
    is($@, "SMTP connect failed: Connection refused\n", 'says so');
    ok(!eval { Lyn::Cache::RedisStore->new(host => '127.0.0.1', port => $port)->get('x'); 1 }, 'Redis');
    is($@, "Redis connect failed (127.0.0.1:$port): Connection refused\n", 'says so');
    my $server = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1) or die $!;
    is(Lyn::Errors::connect_problem(IO::Socket::INET->new(PeerHost => '127.0.0.1', PeerPort => $server->sockport, Proto => 'tcp', Timeout => 5)), undef, 'one that answers');
    is(Lyn::Errors::connect_problem(IO::Socket::INET->new(Proto => 'udp')), 'no answer', 'none that says why');
    { local $! = 0; is(Lyn::Errors::connect_problem(undef), 'no answer', 'no socket at all') }
};

done_testing;
