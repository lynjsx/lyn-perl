use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use File::Temp qw(tempdir);
use JSON::PP ();
use LynTest::App qw(ask app_dir spew slurp json);
use Lyn::Auth;
use Lyn::Db;
use Lyn::Http::App;
use Lyn::Runtime::LiveHub;

# The numbers of live events never start over while pages are open, and none is skipped: a page keeps the largest number
# it has seen, and asks for what came after it (runtime/live.js)
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'live-numbers-test-secret-0123456789';
$_->reset for qw(Lyn::Db Lyn::Auth Lyn::Runtime::LiveHub);
my @KINDS = ([ 'in memory', sub { Lyn::Runtime::LiveHub->new(@_) } ], [ 'in a folder', sub { Lyn::Runtime::LiveHub->new(@_)->use_directory(tempdir(CLEANUP => 1)) } ]);

for my $kind (@KINDS) {
    my ($name, $new) = @$kind;
    subtest "$name: a restart" => sub {
        my $before = $new->();
        is($before->cursor, 0, 'nothing yet');
        my @id = map { $before->notify('orders', { n => $_ })->{id} } 1 .. 5;
        is_deeply([ sort { $a <=> $b } @id ], \@id, 'each number is higher than the last');
        is(scalar(keys %{ { map { $_ => 1 } @id } }), 5, 'also at the same moment');
        cmp_ok(abs($id[0] / 1000 - time), '<', 10, 'from the clock');
        my ($seen) = $before->news(0, ['orders']);
        is($seen, $id[4]);

        select undef, undef, undef, 0.05;    # (a restart takes longer than five events)
        my $after = $new->();
        $after->notify('other', 1);
        my $event = $after->notify('orders', { n => 6 });
        my ($cursor, $news) = $after->news($seen, ['orders']);
        cmp_ok($cursor, '>', $seen, 'the number goes on');
        is_deeply([ map { $_->{payload}{n} } @$news ], [6], 'and the event arrives');
        # What this process can't know: something may have come between the two
        ($cursor, $news) = $after->news($seen, [ 'orders', 'users' ]);
        is_deeply([ map { [ @$_{qw(channel payload)} ] } @$news ], [ [ 'users', undef ], [ 'orders', { n => 6 } ] ], 'the other channels have changed, too, for all it knows');
        ok(!(grep { $_->{id} <= $seen || $_->{id} > $cursor } @$news), 'with numbers in between');
        is_deeply(($after->news($cursor, [ 'orders', 'users' ]))[1], [], 'which it says once');
        is_deeply([ map { $_->{channel} } @{ ($after->news(0, [ 'orders', 'users' ]))[1] } ], ['orders'], 'not to a page that has seen nothing');
        is_deeply(($after->news(0, []))[1], [], 'no channels, no events');
    };
    subtest "$name: more events than are kept" => sub {
        my $hub = $new->(max_events => 3);
        my @id = map { $hub->notify('c', $_)->{id} } 1 .. 8;
        is_deeply([ map { $_->{payload} } @{ ($hub->news($id[5], ['c']))[1] } ], [ 7, 8 ], 'those it needs are there');
        is_deeply([ map { $_->{payload} } @{ ($hub->news($id[1], [ 'c', 'd' ]))[1] } ], [ undef, 6, 7, 8 ], 'some are gone: every channel is read again');
    };
}

subtest 'a clock that goes back' => sub {
    my $dir = tempdir(CLEANUP => 1);
    for my $hub (Lyn::Runtime::LiveHub->new, Lyn::Runtime::LiveHub->new->use_directory($dir)) {
        my $first = $hub->notify('c')->{id};
        no warnings 'redefine';
        local *Lyn::Runtime::LiveHub::time = sub { 1_000_000 };
        is($hub->notify('c')->{id}, $first + 1);
    }
};

subtest 'the folder\'s files' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $hub = sub { Lyn::Runtime::LiveHub->new->use_directory($dir) };
    my ($a, $b) = ($hub->(), $hub->());
    my $last = $a->notify('c', 0)->{id};
    for my $case ([ 'lost', sub { unlink "$dir/events.seq" } ], [ 'damaged', sub { spew("$dir/events.seq", "x\n") } ], [ 'emptied', sub { spew("$dir/events.seq", '') } ], [ 'old', sub { spew("$dir/events.seq", '3') } ]) {
        my ($what, $do) = @$case;
        $do->();
        my @warned;
        local $SIG{__WARN__} = sub { push @warned, @_ };
        no warnings 'redefine';
        local *Lyn::Runtime::LiveHub::time = sub { 1_000 };    # (the clock doesn't help)
        my $id = $a->notify('c', $what)->{id};
        is($id, $last + 1, "events.seq is $what: the number goes on");
        is_deeply([ map { $_->{payload} } @{ ($b->news($last, ['c']))[1] } ], [$what], 'and another process hears of it');
        is_deeply(\@warned, []);
        $last = $id;
    }
    unlink "$dir/events.log", "$dir/events.seq";
    $b->notify('c', 'new log');
    is_deeply([ map { $_->{payload} } @{ ($a->news($last, ['c']))[1] } ], ['new log'], 'both are lost');
    is(0 + slurp("$dir/events.seq"), $a->cursor, 'the number is kept again');
};

subtest 'a page and the changes that come while it is made' => sub {
    our $During;
    my $app = Lyn::Http::App->from_dir(app_dir(
        'ui/pages/index.lynp' => "sub Home() { my \$n = main::answer(); return <main><Part first={\$n}/></main>; }\n",
        'ui/components/Part.lynp' => "sub Part(\$first) { my \$a = live('orders', \$first); my \$b = live('users', main::answer()); return <p>{\$a}{\$b}</p>; }\n",
    ), dev => 1);
    my $hub = $app->project->live_hub;
    my $n = 1;
    no warnings 'once';
    *main::answer = sub { my $was = $n; $During->() if $During; return $was };
    $hub->notify('orders');
    my $from = $hub->cursor;
    # The value changes just after it was read
    $During = sub { undef $During; $n++; $hub->notify('orders', $n) };
    my $page = ask($app, GET => '/')->{body};
    my ($state) = $page =~ m{data-pe-state="i1">(.*?)</script>} or diag $page;
    my $live = JSON::PP->new->decode($state)->{live};
    is_deeply([ map { $live->{$_}{cursor} } qw(a b) ], [ $from, $from ], 'all its live values start where it began');
    my $asked = "channels=orders,users&grants=$live->{a}{grant},$live->{b}{grant}";
    my $news = json(ask($app, GET => "/_lyn/live?$asked&since=$from"));
    is_deeply([ map { $_->{payload} } @{ $news->{events} } ], [2], 'so the change arrives, also at the component that was given the value');
    is($news->{cursor}, $hub->cursor);
    my $stream = ask($app, GET => "/_lyn/live?$asked&since=$from&stream=1")->{body};
    like($stream, qr/"payload":2/, 'as a stream too') and like($stream, qr/"cursor":$news->{cursor}\b/);
    my $res = ask($app, GET => "/_lyn/live?$asked&since=$news->{cursor}");
    is_deeply(json($res), { cursor => $news->{cursor}, events => [] });
    is(ask($app, GET => "/_lyn/live?$asked&since=$news->{cursor}", headers => { 'If-None-Match' => $res->{headers}{etag} })->{status}, 304, 'nothing new');

    # The dev server starts again: the page that is open still hears of the next change
    Lyn::Runtime::LiveHub->reset;
    $app = Lyn::Http::App->from_dir($app->config->root, dev => 1);
    is_deeply(json(ask($app, GET => "/_lyn/live?$asked&since=$news->{cursor}", headers => { 'If-None-Match' => $res->{headers}{etag} }))->{events}, [], 'nothing yet');
    select undef, undef, undef, 0.05;
    $app->project->live_hub->notify('orders', 99);
    my $next = json(ask($app, GET => "/_lyn/live?$asked&since=$news->{cursor}"));
    is_deeply([ map { [ @$_{qw(channel payload)} ] } @{ $next->{events} } ], [ [ 'users', undef ], [ 'orders', 99 ] ], 'after a restart');
    cmp_ok($next->{cursor}, '>', $news->{cursor});
};

done_testing;
