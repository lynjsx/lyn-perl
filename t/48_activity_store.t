use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use Encode ();
use File::Temp qw(tempdir);
use IO::Socket::INET;
use MIME::Base64 ();
use POSIX ();
use Sys::Hostname ();
use Time::HiRes ();
use Time::Local ();
use LynTest::App qw(app_dir spew slurp studio quietly);
use LynTest::Shapes;
use Lyn::Auth;
use Lyn::Cache;
use Lyn::Dev::ActivityStore;
use Lyn::Http::App;
use Lyn::Mail;
use Lyn::Queue;
use Lyn::Schedule;
use Lyn::Text;

# What Studio keeps for Sent Mail and Schedules: when it keeps anything, how much, and that keeping never changes a mail
# or a task. Also what those two do without Studio.
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'activity-test-secret-0123456789abcdef';
my $STORE = 'Lyn::Dev::ActivityStore';
my $MASK  = "\x{2022}" x 8;
my $ALL   = join '', map { chr } 0 .. 255;    # every byte value

# Runs $cb as in a server with Studio (prove says that this is a test run, and then nothing is kept)
sub with_store ($cb) {
    my $dir = tempdir(CLEANUP => 1);
    local $ENV{HARNESS_ACTIVE};
    local $Lyn::Dev::ActivityStore::KEEP_IN;
    my $store = $STORE->keep_in("$dir/cache")->start;
    Lyn::Mail->reset;
    $cb->($store, "$dir/cache/studio");
    Lyn::Mail->reset;
    return;
}
sub mail (%o) {
    return { from => 'a@x.example', to => ['b@x.example'], cc => [], bcc => [], subject => 'S', text => 'T', html => undef, headers => [],
        attachments => [], transport => 'smtp', status => 'sent', error => undef, at => Time::HiRes::time(), %o };
}

subtest 'when it keeps, and when not' => sub {
    with_store(sub ($store, $dir) {
        my $sent = Lyn::Mail->driver;
        my $keeps = sub { return $STORE->keeping ? 1 : 0 };
        is($keeps->(), 1, 'a server with Studio, in development');
        ok(!$ENV{HARNESS_ACTIVE}, '(not as a test run)');
        {
            local $ENV{HARNESS_ACTIVE} = 1;
            is($keeps->(), 0, 'not in a test run');
        }
        for my $env ([ LYN_ENV => 'test' ], [ APP_ENV => ' Testing ' ], [ PLACK_ENV => 'test' ], [ LYN_ENV => 'production' ]) {
            local $ENV{ $env->[0] } = $env->[1];
            is($keeps->(), 0, "not with $env->[0]=$env->[1]");
            Lyn::Mail->deliver(to => 'a@x.example', text => 'x');
        }
        is_deeply($store->mails, [], 'and no mail stays');
        is(scalar @{ $sent->sent }, 4, 'though each was sent');

        my $on = $store->on;
        is($on->{machine}, Lyn::Text->chars(Sys::Hostname::hostname()), 'on.json names this machine');
        cmp_ok(abs($on->{until} - time() - 86_400), '<=', 5, 'for 24 hours');
        $store->_write('on.json', { %$on, machine => 'another' });
        is($keeps->(), 0, 'not in a folder that was copied here');
        $store->_write('on.json', { machine => $on->{machine}, until => time() + 100 });
        $store->add_mail(mail());
        is(scalar @{ $store->mails }, 1, '(a mail)');
        $store->renew;
        cmp_ok($store->on->{until}, '>', time() + 86_000, 'a request of Studio makes it last');
        $store->_write('on.json', { machine => $on->{machine}, until => time() - 1 });
        is($keeps->(), 0, 'not when nobody opened Studio for a day');
        is_deeply($store->mails, [], 'and then what was kept is gone');
        for my $broken ('', '{', '[]', '{"until":"soon","machine":"x"}', '{"machine":"x"}', "\xff") {
            spew("$dir/on.json", $broken);
            is($keeps->(), 0, "not when on.json says $broken");
        }
        unlink "$dir/on.json";
        is($keeps->(), 0, 'nor without it');
        {
            local $ENV{LYN_ENV} = 'production';
            $store->renew;
            ok(!-e "$dir/on.json", 'production never turns it on');
        }
        is($STORE->keep_in(undef), undef, 'and it can be turned off');
        is($keeps->(), 0, 'for this process');
    });
};

subtest 'only this user can read it' => sub {
    plan skip_all => 'no such modes here' if $^O eq 'MSWin32';
    with_store(sub ($store, $dir) {
        $store->add_mail(mail());
        $store->run_ended($store->run_started('a' x 40), 'ran', 1, undef, [ 'a' x 40 ]);
        my $mode = sub ($path) { return sprintf '%o', (stat $path)[2] & 0777 };
        is($mode->($_), '700', "$_ is private") for $dir, "$dir/mail", "$dir/runs";
        is($mode->($_), '600', 'as is each file') for "$dir/on.json", "$dir/schedule.json", glob("$dir/mail/*");
        chmod 0755, $dir;
        ok(!$STORE->keeping, 'a folder that others can open is not used');
        $store->renew;
        $store->_write('on.json', { %{ $store->on }, until => time() + 100 });
        $store->renew;
        is($mode->($dir), '700', 'until Studio has closed it');
        ok($STORE->keeping, 'then it is');
    });
    my $top = tempdir(CLEANUP => 1);
    mkdir "$top/elsewhere", 0700;
    mkdir "$top/cache",     0700;
    symlink "$top/elsewhere", "$top/cache/studio";
    my $store = $STORE->new("$top/cache")->start;
    $store->add_mail(mail());
    is_deeply([ glob "$top/elsewhere/*" ], [], 'nothing is written through a link');
    SKIP: {
        skip 'root may write everywhere', 1 if $> == 0;
        chmod 0500, "$top/elsewhere";
        my $none = $STORE->new("$top/elsewhere/cache")->start;
        is(eval { $none->add_mail(mail()); $none->run_ended($none->run_started('a' x 40), 'ran', 1, undef, []); 'fine' }, 'fine', 'a disk that can only be read stops nothing');
        chmod 0700, "$top/elsewhere";
    }
};

subtest 'how much it keeps' => sub {
    with_store(sub ($store, $dir) {
        my $now = Time::HiRes::time();
        $store->add_mail(mail(subject => "n$_", at => $now - 100 + $_)) for 1 .. 53;
        my @kept = @{ $store->mails };
        is(scalar @kept, 50, '50 mails');
        is_deeply([ map { $_->{subject} } @kept[ 0, 49 ] ], [ 'n53', 'n4' ], 'the newest, first');
        is(scalar(() = glob "$dir/mail/*"), 50, 'and no more files');
        $store->add_mail(mail(subject => 'old', at => $now - 86_500));
        ok(!grep({ $_->{subject} eq 'old' } @{ $store->mails }), 'an old one doesn\'t take the place of a new one');
        $store->clear_mails;
        $store->add_mail(mail(subject => 'old', at => $now - 86_500));
        $store->add_mail(mail(subject => 'yesterday', at => $now - 86_000));
        is_deeply([ map { $_->{subject} } @{ $store->mails } ], ['yesterday'], 'none older than a day');
        $store->clear_mails;
        is_deeply([ glob "$dir/mail/*" ], [], 'cleared');

        # 8 MiB of files: with 512 KiB of text in each, 15 of them
        $store->add_mail(mail(subject => $_, text => 'x' x 300_000, html => 'y' x 300_000)) for 1 .. 18;
        my $some = $store->mails;
        is(scalar @$some, 15, '8 MiB of them');
        is($some->[0]{subject}, '18', 'the newest again');
        ok($some->[0]{cut}, 'one that is cut says so');
        is(length $some->[0]{text}, 256 * 1024 + 1, 'after 256 KiB and an ellipsis');
        $store->clear_mails;

        $store->add_mail(mail(text => ('é' x (128 * 1024)) . 'z', html => 'ok'));
        my ($cut) = @{ $store->mails };
        is($cut->{text}, ('é' x (128 * 1024)) . '…', 'never in the middle of a character');
        $store->add_mail(mail(text => 'é' x (128 * 1024)));
        ok(!$store->mails->[0]{cut}, 'exactly 256 KiB is whole');

        $store->clear_mails;
        my $began = Time::HiRes::time();
        Lyn::Mail->deliver(to => 'a@x.example', subject => "\xff" x 2000, text => "\xff" x 12_000_000, html => "\xc3" x 12_000_000);
        cmp_ok(Time::HiRes::time() - $began, '<', 3, '24 MB that are no UTF-8 cost no more than what is kept');
        is(length $store->mails->[0]{text}, 256 * 1024 / 2 + 1, 'the start of them') or diag length $store->mails->[0]{text};
        $store->clear_mails;
        my $long = 'ж' x 1500;
        $store->add_mail(mail(subject => $long, to => [ map { "u$_\@x.example" } 1 .. 130 ], cc => ['c@x.example'], bcc => ['d@x.example'],
            headers => [ [ 'reply-to' => 'r@x.example' ], [ To => 'never' ], map { [ "X-$_" => $long ] } 1 .. 120 ],
            attachments => [ map { { name => "$_.txt", type => 'text/plain', bytes => $_ } } 1 .. 120 ], status => 'failed', error => 'no ' . $long));
        my $mail = $store->mails->[0];
        is($mail->{subject}, ('ж' x 1000) . '…', 'a subject of 1,000 characters');
        is(scalar @{ $mail->{to} }, 100, '100 recipients of each kind');
        is($mail->{recipients}, 132, 'but it counts them all');
        is(scalar @{ $mail->{headers} }, 100, '100 headers');
        is($mail->{headers}[0]{name}, 'X-1', 'without those that are shown elsewhere');
        is($mail->{replyTo}, 'r@x.example', 'as this one is');
        is(length $mail->{headers}[0]{value}, 1001, 'each cut too');
        is(scalar @{ $mail->{attachments} }, 100, '100 attachments');
        is(length $mail->{error}, 1001, 'and the error');

        # Files that aren't a mail's
        my $newer = sprintf('%016.0f', (Time::HiRes::time() + 5) * 1e6);
        spew("$dir/mail/$newer-0000000$_.json", (('{'), ('[]'), ('{"id":1}'), (''))[$_]) for 0 .. 3;
        spew("$dir/mail/x.tmp", 'half');
        is(scalar @{ $store->mails }, 1, 'a file that is no mail is passed over');
        ok(-e "$dir/mail/x.tmp", 'one that is being written stays');
        utime time() - 100, time() - 100, "$dir/mail/x.tmp";
        $store->mails;
        ok(!-e "$dir/mail/x.tmp", 'until its process must be gone');
    });
};

subtest 'a mail as it was sent, and what Studio says of it' => sub {
    with_store(sub ($store, $dir) {
        my $app  = Lyn::Http::App->from_dir(app_dir('lyn.json' => '{"name": "M"}', 'ui/pages/index.lynp' => "sub Home() { return <p>Hi</p>; }\n"), dev => 1);
        my $home = $app->project->config->cache_dir;
        $store = $STORE->keep_in($home)->start;
        my $last = sub {
            my ($status, $list) = studio($app, 'mail');
            is_deeply(LynTest::Shapes->problems(mail => $list), [], 'the list is right');
            my $mail = studio($app, "mail/message?id=$list->{messages}[0]{id}");
            is_deeply(LynTest::Shapes->problems('mail/message' => $mail), [], 'the mail too');
            return $mail;
        };

        # Texts that look alike and differ inside, and characters of every width
        my ($latin, $wide) = ("caf\xe9", "caf\xe9");
        utf8::downgrade($latin);
        utf8::upgrade($wide);
        my $bytes = Encode::encode('UTF-8', 'Žluťoučký 🐎');
        Lyn::Mail->deliver(to => [ 'ann@x.example', 'bob@x.example' ], from => 'Shop <s@x.example>', subject => $latin, text => $wide, html => '<p>Žluťoučký 🐎</p>',
            headers => { 'Reply-To' => 'help@x.example', 'X-Note' => $bytes, 'Cc' => 'copy@x.example', 'Bad Name' => 'x' },
            attachments => [ { filename => "\x{17d}.bin", content => $ALL }, { filename => 'w.txt', content => 'Ž' }, { path => __FILE__ }, 'junk', { path => '/none' } ]);
        my $mail = $last->();
        is($mail->{subject}, 'café', 'a text that is not marked as characters');
        is($mail->{text},    'café', 'one that is');
        is($mail->{html}, '<p>Žluťoučký 🐎</p>', 'beyond Latin-1');
        is_deeply($mail->{headers}, [ { name => 'X-Note', value => 'Žluťoučký 🐎' } ], 'one of UTF-8 bytes; headers that Lyn does not send are not there');
        is($mail->{replyTo}, 'help@x.example', 'Reply-To');
        is_deeply([ @$mail{qw(from to cc bcc recipients transport status error cut)} ],
            [ 'Shop <s@x.example>', [ 'ann@x.example', 'bob@x.example' ], ['copy@x.example'], [], 3, 'memory', 'logged', undef, JSON::PP::false ], 'the rest');
        is_deeply([ map { [ @$_{qw(name type bytes)} ] } @{ $mail->{attachments} } ], [ [ "\x{17d}.bin", 'application/octet-stream', 256 ], [ 'w.txt', 'application/octet-stream', 2 ],
            [ '48_activity_store.t', 'application/octet-stream', -s __FILE__ ], [ 'none', 'application/octet-stream', 0 ] ], 'the attachments');

        # Drivers of the app's own: they may use Cc and Bcc, and their errors may hold a password
        {
            package T::Postbox;
            sub new { bless { die => $_[1] }, $_[0] }
            sub deliver { my ($self, $m) = @_; die $self->{die} if $self->{die}; return 1 }
        }
        Lyn::Mail->use_driver(T::Postbox->new);
        Lyn::Mail->deliver(to => 'ann@x.example', subject => 'S', text => 'T', headers => { cc => '"B, C" <b@x.example>, c@x.example', Bcc => 'd@x.example', 'X-A' => 1 });
        $mail = $last->();
        is_deeply([ @$mail{qw(cc bcc recipients transport status)} ], [ [ '"B, C" <b@x.example>', 'c@x.example' ], ['d@x.example'], 4, 'Postbox', 'sent' ], 'copies by header');
        is_deeply($mail->{headers}, [ { name => 'X-A', value => '1' } ], 'and its other headers');
        Lyn::Mail->use_driver(T::Postbox->new("connect smtp://me:S3cr/et\@1\@mail.x.example failed at /srv/app/x.pl line 3.\n"));
        is(eval { Lyn::Mail->deliver(to => 'ann@x.example', subject => 'S', text => 'T'); 1 }, undef, 'a mail that fails');
        like($@, qr/\Aconnect smtp:.*S3cr/, 'fails as before');
        $mail = $last->();
        is_deeply([ @$mail{qw(status error)} ], [ 'failed', "connect smtp://$MASK\@mail.x.example failed" ], 'Studio says why, without the password');
        Lyn::Mail->use_driver(T::Postbox->new(bless {}, 'T::Quiet'));
        eval { Lyn::Mail->deliver(to => 'ann@x.example', text => 'T') };
        is(ref $@, 'T::Quiet', 'an exception that is an object');
        like($last->()->{error}, qr/\S/, 'has a text');

        # Whoever uses Studio keeps it on
        $store->_write('on.json', { %{ $store->on }, until => time() + 100 });
        studio($app, 'overview');
        cmp_ok($store->on->{until}, '>', time() + 86_000, 'a request to Studio: for another 24 hours');

        # A subject and texts that are missing
        Lyn::Mail->reset;
        Lyn::Mail->deliver(to => 'ann@x.example');
        $mail = $last->();
        is_deeply([ @$mail{qw(subject text html)} ], [ '', undef, undef ], 'nothing in it');

        # No request takes a file's name
        for my $id ('../on', '..%2Fon', 'nope', '%00', "$mail->{id}.json") {
            is((studio($app, "mail/message?id=$id"))[0], 404, "$id is no mail");
        }
        is((studio($app, 'mail/message'))[0], 400, 'nor is none');
        is((studio($app, 'mail/clear', {}))[0], 200, 'cleared');
        is_deeply(studio($app, 'mail')->{messages}, [], 'none left');
        is((studio($app, "mail/message?id=$mail->{id}"))[0], 404, 'nor by its id');
    });
};

# A server that takes one mail and says what it read; $end: what it does once it has the message
sub smtp ($cb, $end = '250 queued') {
    my $log = File::Temp->new;
    my $srv = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1) or die "listen: $!";
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        alarm 20;
        my $c = $srv->accept or POSIX::_exit(1);
        binmode $_ for $c, $log;
        print $c "220 mock\r\n";
        while (my $line = <$c>) {
            print $log $line;
            if ($line =~ /\ADATA/) {
                print $c "354 go\r\n";
                while (my $d = <$c>) { print $log $d; last if $d eq ".\r\n" }
                last unless length $end;
                print $c "$end\r\n";
                last;    # (and hangs up without waiting for QUIT)
            }
            print $c "250 ok\r\n";
        }
        close $log;
        POSIX::_exit(0);
    }
    my $driver = Lyn::Mail::SmtpDriver->new(host => '127.0.0.1', port => $srv->sockport);
    close $srv;
    my $ok  = eval { $cb->($driver); 1 };
    my $err = $ok ? '' : $@;
    waitpid $pid, 0;
    return ($err, slurp("$log"));
}
sub attached ($wire) { return [ map { MIME::Base64::decode_base64($_) } $wire =~ /Content-Disposition: attachment[^\r]*\r\n\r\n(.*?)\r\n--/gs ] }

subtest 'copies' => sub {
    with_store(sub ($store, $dir) {
        my ($err, $wire) = smtp(sub ($driver) {
            Lyn::Mail->use_driver($driver);
            Lyn::Mail->deliver(to => 'ann@x.example', text => 'T', headers => { CC => '"B, \\"C\\"" <b@x.example>, c@x.example', Bcc => [ 'D <d@x.example>', 'e@x.example' ] });
        });
        is($err, '', 'sent');
        is_deeply([ $wire =~ /^RCPT TO:<(.*?)>/gm ], [ map { "$_\@x.example" } qw(ann b c d e) ], 'to each of them');
        like($wire, qr/^To: ann\@x\.example\r\nCc: b\@x\.example, c\@x\.example\r\n/m, 'Cc is in the mail');
        unlike($wire =~ s/.*^DATA//msr, qr/^bcc:|[de]\@x/mi, 'Bcc isn\'t');    # (the Message-ID starts with the time in hexadecimal digits: some minutes hold bcc)
        my $kept = $store->mails->[0];
        is($kept->{recipients}, 5, 'Studio counts them');
        ($err, $wire) = smtp(sub ($driver) { $driver->deliver({ to => 'ann@x.example', headers => { Bcc => 'no address' } }) });
        like($err, qr/Invalid email address/, 'one that is no address stops the mail');
    });
};

subtest 'every byte of an attachment arrives, now and from the queue' => sub {
    my $marked = $ALL;
    utf8::upgrade($marked);    # (`eq` to $ALL, but marked as characters: then it is a text, sent as UTF-8)
    my $as_text = Encode::encode('UTF-8', $ALL);
    my $file = File::Temp->new;
    binmode $file;
    print $file $ALL;
    close $file;
    my @what = (to => 'b@x.example', from => 'a@x.example', subject => "Gr\x{fc}\x{df}e \x{1F40E}", text => Encode::encode('UTF-8', "Žlu\n"), html => '<p>Žlu</p>',
        attachments => [ { filename => 'all.bin', content => $ALL }, { filename => 'text.txt', content => $marked }, { path => "$file" }, { filename => 'empty' } ]);
    my $name = "$file" =~ s{.*/}{}r;
    for my $how ('now', 'from the queue', 'from a queue in files', 'at the second try') {
        with_store(sub ($store, $dir) {
            Lyn::Queue->reset;
            my $jobs = tempdir(CLEANUP => 1);
            Lyn::Queue->use_directory($jobs) if $how =~ /files|try/;
            my ($err, $wire) = smtp(sub ($driver) {
                my @list = map { ref($_) eq 'HASH' ? {%$_} : $_ } @{ $what[-1] };
                if ($how eq 'now') { Lyn::Mail->use_driver($driver); return Lyn::Mail->deliver(@what) }
                Lyn::Mail->deliver(@what, queue => { max_attempts => 3 });
                is_deeply($what[-1], \@list, "$how: the caller's list stays as it is");
                if ($how =~ /files|try/) {    # (another process takes it)
                    Lyn::Queue->reset;
                    Lyn::Queue->use_directory($jobs);
                }
                if ($how =~ /try/) {
                    Lyn::Mail->use_driver(Lyn::Mail::SmtpDriver->new(host => '127.0.0.1', port => 1));
                    is(Lyn::Queue->work_next->{status}, 'queued', 'the first try fails');
                    $_->{available_at} = 0 for values %{ Lyn::Queue->manager->{jobs} };
                    opendir my $dh, $jobs or die $!;
                    for my $f (grep { /\.json\z/ } readdir $dh) { spew("$jobs/$f", slurp("$jobs/$f") =~ s/"available_at":[0-9.]+/"available_at":0/r) }
                    Lyn::Queue->reset;
                    Lyn::Queue->use_directory($jobs);
                }
                Lyn::Mail->use_driver($driver);
                my $job = Lyn::Queue->work_next;
                die $job->{error} if $job->{status} ne 'completed';
            });
            is($err, '', "$how: the server hung up once it had the message, which is no error");
            is_deeply(attached($wire), [ $ALL, $as_text, $ALL, '' ], "$how: all 256 byte values, a marked text, a file");
            like($wire, qr/filename="all\.bin".*filename="text\.txt".*filename="\Q$name\E".*filename="empty"/s, "$how: under their names");
            my $said = Encode::decode('UTF-8', $wire);
            like($said, qr/Žlu\r\n.*<p>Žlu<\/p>/s, "$how: texts of bytes and of characters");
            unlike($said, qr/Å½/, 'none encoded twice');
            like($wire, qr/^Subject: =\?UTF-8\?B\?\Q${\ MIME::Base64::encode_base64(Encode::encode('UTF-8', "Grüße 🐎"), '')}\E\?=\r$/m, "$how: the subject");
            my $mails = $store->mails;
            my $kept  = $mails->[0];
            is_deeply([ map { $_->{status} } @$mails ], $how =~ /try/ ? [ 'sent', 'failed' ] : ['sent'], "$how: Sent Mail has each try");
            is_deeply([ @$kept{qw(subject text html transport)} ], [ "Grüße 🐎", "Žlu\n", '<p>Žlu</p>', 'smtp' ], "$how: with its texts");
            is_deeply([ map { [ @$_{qw(name bytes)} ] } @{ $kept->{attachments} } ], [ [ 'all.bin', 256 ], [ 'text.txt', length $as_text ], [ $name, 256 ], [ 'empty', 0 ] ], "$how: and attachments");
            is_deeply([ map { $_->{name} } @{ $kept->{headers} } ], [ 'Date', 'Message-ID' ], "$how: and the headers the driver wrote");
            Lyn::Queue->reset;
        });
    }
    for my $case ([ '', qr/closed the connection/, 'hangs up before it' ], [ '554 no', qr/554 no/, 'refuses it' ]) {
        my ($err) = smtp(sub ($driver) { $driver->deliver({ to => 'b@x.example', from => 'a@x.example', text => 'x' }) }, $case->[0]);
        like($err, $case->[1], "a server that $case->[2] did not take the message");
    }
    Lyn::Mail->reset;
};

subtest 'the scheduler goes on' => sub {
    my @tasks = @Lyn::Schedule::TASKS;
    Lyn::Schedule->reset;
    my @ran;
    my $note = sub ($name) { return sub (@) { push @ran, $name } };
    Lyn::Schedule->every_minute('one', $note->('one'));
    Lyn::Schedule->every_minute('breaks', sub (@) { die "redis://u:S3cr/et\@1\@h is down\n" });
    Lyn::Schedule->every_minute('Žlu', $note->('three'));
    my (undef, undef, $said) = quietly(sub { Lyn::Schedule->cron('odd', '61 * * * *', $note->('odd')) });
    like($said, qr/\Aschedule: odd will not run: Invalid cron expression "61 \* \* \* \*": "61" isn't/, 'an expression that means nothing is reported when it is registered');
    my ($ran, undef, $err) = quietly(sub { my $names = Lyn::Schedule->run_due(time(), failed => \my @failed); return [ $names, \@failed ] });
    is_deeply($ran, [ [ 'one', 'Žlu' ], [ 'odd', 'breaks' ] ], 'after one that fails the others run, and one that never can counts as failed');
    is_deeply(\@ran, [ 'one', 'three' ], 'each once');
    like($err, qr/^schedule: breaks failed: redis/m, 'and the failure is reported');

    # The cache is down: a task with a lock doesn't run, the others do
    {
        package T::Down;
        sub new { bless {}, shift }
        our $AUTOLOAD;
        sub AUTOLOAD { return if $AUTOLOAD =~ /DESTROY/; die "Redis connect failed (h:6379): refused\n" }
        sub can { return $_[0]->SUPER::can($_[1]) }
    }
    Lyn::Schedule->reset;
    @ran = ();
    Lyn::Schedule->every_minute('locked', $note->('locked'), without_overlapping => 1);
    Lyn::Schedule->every_minute('free', $note->('free'));
    Lyn::Cache->use_store(T::Down->new);
    ($ran, undef, $err) = quietly(sub { Lyn::Schedule->run_due });
    is_deeply([ $ran, \@ran ], [ ['free'], ['free'] ], 'with the cache down');
    like($err, qr/^schedule: locked did not run\. No lock against overlapping: Redis connect failed/m, 'says why');
    Lyn::Cache->reset;

    # The lock: another process has it, and a run that took longer than its lock lasts
    my $lock = 'schedule:running:locked';
    Lyn::Cache->put($lock, 'other:1', ttl => 60);
    is(Lyn::Schedule->run_now($Lyn::Schedule::TASKS[0])->{status}, 'skipped', 'still running elsewhere');
    is(Lyn::Cache->get($lock), 'other:1', 'and its lock stays');
    Lyn::Cache->forget($lock);
    Lyn::Schedule->reset;
    Lyn::Schedule->every_minute('locked', sub (@) { Lyn::Cache->put($lock, 'other:2', ttl => 60) }, without_overlapping => 1);
    is(Lyn::Schedule->run_now($Lyn::Schedule::TASKS[0])->{status}, 'ran', 'one that outlived its lock');
    is(Lyn::Cache->get($lock), 'other:2', 'leaves the lock of the next run alone');
    Lyn::Cache->forget($lock);
    Lyn::Schedule->reset;
    Lyn::Schedule->every_minute('locked', sub (@) { push @ran, Lyn::Cache->get($lock); die { code => 7 } }, without_overlapping => 1);
    my ($result) = quietly(sub { Lyn::Schedule->run_now($Lyn::Schedule::TASKS[0]) });
    is($result->{status}, 'failed', 'a task that fails');
    is_deeply($result->{error}, { code => 7 }, 'with whatever it died with');
    like($ran[-1], qr/:$$\z/, 'had the lock');
    is(Lyn::Cache->get($lock), undef, 'and gives it back');
    Lyn::Cache->reset;
    @Lyn::Schedule::TASKS = @tasks;
};

subtest 'a transaction that a task leaves open' => sub {
    plan skip_all => 'DBD::SQLite not available' unless eval { require DBI; require DBD::SQLite; 1 };
    my $dir = tempdir(CLEANUP => 1);
    Lyn::Db->reset;
    Lyn::Db->connect("$dir/a.db", dbh => DBI->connect("dbi:SQLite:dbname=$dir/a.db", '', '', { RaiseError => 1, PrintError => 0 }));
    Lyn::Db->connection->execute('CREATE TABLE t (n INTEGER)');
    Lyn::Schedule->reset;
    Lyn::Schedule->every_minute('leaves', sub (@) { Lyn::Db->connection->{native}->begin_work; Lyn::Db->connection->execute('INSERT INTO t VALUES (1)'); die "x\n" });
    Lyn::Schedule->every_minute('writes', sub (@) { Lyn::Db->connection->execute('INSERT INTO t VALUES (2)') });
    quietly(sub { Lyn::Schedule->run_due });
    ok(!Lyn::Db->connection->in_transaction, 'is rolled back');
    is_deeply(Lyn::Db->connection->query('SELECT n FROM t'), [ { n => 2 } ], 'and the next task writes for itself');
    Lyn::Db->connection->{native}->begin_work;
    Lyn::Schedule->run_now($Lyn::Schedule::TASKS[1]);
    ok(Lyn::Db->connection->in_transaction, 'one that was open before stays');
    Lyn::Db->connection->{native}->rollback;
    Lyn::Db->reset;
    Lyn::Schedule->reset;
};

subtest 'cron expressions' => sub {
    local $ENV{TZ} = 'UTC';
    POSIX::tzset();
    my $S = 'Lyn::Schedule';
    my $t = Time::Local::timegm(0, 30, 10, 20, 11, 2026);    # Sunday, 20 December 2026, 10:30
    my %matches = (
        '30 10 * * 7' => 1, '30 10 * * 0' => 1, '30 10 * * 5-7' => 1, '30 10 * * 1-6' => 0, '30 10 * * 1' => 0, '*/15 * * * *' => 1, '*/7 * * * *' => 0,
        '10-40/10 * * * *' => 1, '11-40/10 * * * *' => 0, '0,30 * 20 12 *' => 1, '* * */5 * *' => 1, '* * */6 * *' => 0, '30 10 20 1-6,12 *' => 1,
    );
    is($S->matches($_, $t), $matches{$_}, "$_: $matches{$_}") for sort keys %matches;
    for my $bad ('', '* * * *', '* * * * * *', '60 * * * *', '* 24 * * *', '* * 0 * *', '* * 32 * *', '* * * 13 *', '* * * 0 *', '* * * * 8', '* * * * MON', '5/15 * * * *',
        '*/0 * * * *', '9-5 * * * *', ', * * * *', '1,,2 * * * *', '-1 * * * *', '1- * * * *', '٣ * * * *', '99999999999999999999 * * * *', '@daily') {
        like($S->problem($bad), qr/\AInvalid cron expression /, "[$bad] can't be read");
        is_deeply([ $S->matches($bad, $t), $S->next_run($bad, $t) ], [ 0, undef ], 'so it never runs');
    }
    is($S->problem(undef) =~ /0 fields/ ? 1 : 0, 1, 'nor one that is missing');
    is($S->problem("  1\t2 3 4 5 "), undef, 'spaces and tabs between them');
    my %next = ('30 10 * * *' => 86_400, '31 10 * * *' => 60, '0 0 * * 1' => 13.5 * 3600, '0 0 1 1 *' => 11 * 86_400 + 13.5 * 3600);
    is($S->next_run($_, $t), $t + $next{$_}, "the next $_") for sort keys %next;
    is($S->next_run('0 0 29 2 *', $t), Time::Local::timegm(0, 0, 0, 29, 1, 2028), 'the next 29 February');
    is($S->next_run('0 0 30 2 *', $t), undef, 'a day there never is');
    # The clocks: 2:30 isn't there on 14 March 2027 in New York and runs at 3:00 instead; 1:30 is there twice on 7 November
    $ENV{TZ} = 'America/New_York';
    POSIX::tzset();
    is($S->next_run('30 2 * * *', Time::Local::timegm(0, 0, 5, 14, 2, 2027)), Time::Local::timegm(0, 0, 7, 14, 2, 2027), 'a time that the clocks skip');
    my $first = $S->next_run('30 1 * * *', Time::Local::timegm(0, 0, 5, 7, 10, 2027));
    is($first, Time::Local::timegm(0, 30, 5, 7, 10, 2027), 'one that comes twice, the first time');
    is($S->next_run('30 1 * * *', $first), Time::Local::timegm(0, 30, 6, 8, 10, 2027), 'then the next day');
};
POSIX::tzset();

subtest 'runs of tasks' => sub {
    with_store(sub ($store, $dir) {
        my @tasks = map { { name => $_ } } 'a', 'b', 'a', 'Ž', Encode::encode('UTF-8', 'Ž');
        my $keys = $STORE->task_keys(\@tasks);
        is(scalar(keys %{ { map { $_ => 1 } @$keys } }), 5, 'a key for each, also of the same name');
        is_deeply([ @{ $STORE->task_keys([ { name => 'new' }, @tasks ]) }[ 1 .. 5 ] ], $keys, 'that stays when another is added');

        my $run = $store->run_started($keys->[0]);
        is_deeply($store->runs, { $keys->[0] => { running => 1, last => undef } }, 'one that goes on');
        $store->run_ended($run, 'failed', 12.504, "redis://:S3cr/et\@1\@h:6379 is down at x.pl line 2.\n", $keys);
        my $last = $store->runs->{ $keys->[0] };
        is($last->{running}, 0, 'then it has ended');
        is_deeply([ @{ $last->{last} }{qw(status durationMs error)} ], [ 'failed', 12.5, "redis://$MASK\@h:6379 is down" ], 'how, and why, without the password');
        cmp_ok(abs($last->{last}{startedAt} - time()), '<=', 3, 'and when');
        is(scalar(() = glob "$dir/runs/*"), 0, 'without a file left');

        # A process that dies in the middle, and one that is killed and took a child along with the lock's file open
        my $pid = fork() // die $!;
        if (!$pid) { $store->run_started($keys->[1]); POSIX::_exit(0) }
        waitpid $pid, 0;
        is_deeply([ @{ $store->runs->{ $keys->[1] }{last} }{qw(status durationMs error)} ], [ 'failed', undef, q{The task's process ended before it finished} ], 'one whose process ended');
        $store->run_ended($store->run_started($keys->[2]), 'ran', 1, undef, $keys);
        is(scalar(() = glob "$dir/runs/*"), 0, 'its file goes with the next run');
        is($store->runs->{ $keys->[1] }{last}{status}, 'failed', 'but it is still known');
        $store->run_ended($store->run_started($keys->[1]), 'ran', 1, undef, $keys);
        is_deeply([ @{ $store->runs->{ $keys->[1] }{last} }{qw(status error)} ], [ 'ran', undef ], 'until the task runs again');

        # One that somebody waited for and that left a process behind, which still holds the lock
        my ($mine, $other) = map { $store->run_started($keys->[$_]) } 3, 4;
        my ($file) = map { $_->{file} } $other;
        spew($file, '1');
        $store->run_died($$, 'it broke', $keys);
        is_deeply([ map { my $r = $store->runs->{ $keys->[$_] }; ($r->{running}, $r->{last} && $r->{last}{error}) } 3, 4 ], [ 0, 'it broke', 1, undef ], 'is over, and another process\'s run isn\'t');
        $store->run_ended($other, 'ran', 1, undef, $keys);
        close $mine->{lock};

        # Tasks that are gone are forgotten; two that end at once are both kept
        $store->run_ended($store->run_started($keys->[0]), 'ran', 1, undef, [ @$keys[ 0, 1 ] ]);
        is_deeply([ sort keys %{ $store->runs } ], [ sort @$keys[ 0, 1 ] ], 'a task that is not there any more is forgotten');
        my @pids;
        for my $n (0 .. 4) {
            my $p = fork() // die $!;
            if (!$p) { $store->run_ended($store->run_started($keys->[$n]), 'ran', 1, undef, $keys); POSIX::_exit(0) }
            push @pids, $p;
        }
        waitpid $_, 0 for @pids;
        is(scalar(keys %{ $store->runs }), 5, 'five processes at once');

        # What isn't one of ours
        spew("$dir/schedule.json", '{"' . $keys->[0] . '":{"at":"x","status":"ran"},"' . $keys->[1] . '":7,"' . $keys->[2] . '":{"at":"1700000000000000-00000000","status":"odd"}}');
        is_deeply($store->runs, {}, 'a file with something else in it');
        spew("$dir/runs/nonsense.run", '1');
        spew("$dir/runs/" . sprintf('%016d-%s-%s.run', 1, '0' x 8, $keys->[0]), '');
        is_deeply($store->runs, {}, 'or one that is about to be locked');

        # Its lock is taken for a moment, as on a busy computer: it is waited for
        pipe my $held, my $holds or die $!;
        my $holder = fork() // die $!;
        if (!$holder) {
            open my $lock, '>', "$dir/schedule.lock" or POSIX::_exit(1);
            flock $lock, 2;
            syswrite $holds, "held\n";
            Time::HiRes::sleep(0.2);
            POSIX::_exit(0);
        }
        close $holds;
        is(readline($held), "held\n", 'another process has the lock');
        $store->run_ended($store->run_started($keys->[1]), 'ran', 1, undef, $keys);
        waitpid $holder, 0;
        is(($store->runs->{ $keys->[1] } // {})->{last}{status}, 'ran', 'a run is noted when the lock was taken for a fifth of a second');
        spew("$dir/schedule.json", '{}');

        # It is taken for longer than a task waits
        open my $lock, '>', "$dir/schedule.lock" or die $!;
        flock $lock, 2;
        my $began = Time::HiRes::time();
        $store->run_ended($store->run_started($keys->[0]), 'ran', 1, undef, $keys);
        cmp_ok(Time::HiRes::time() - $began, '<', 2, 'a task never waits long for Studio');
        is_deeply($store->runs, {}, '(then its run is not kept)');
    });
    is($STORE->reason($_), 'The task failed', 'a failure without a reason') for undef, '', "\n";
};

subtest 'run_now tells Studio' => sub {
    with_store(sub ($store, $dir) {
        Lyn::Schedule->reset;
        my ($during, $done);
        Lyn::Schedule->every_minute('same', sub (@) { $during = $store->runs });
        Lyn::Schedule->every_minute('same', sub (@) { die "no\n" });
        my $keys = $STORE->task_keys(Lyn::Schedule->tasks);
        quietly(sub { Lyn::Schedule->run_due });
        is_deeply($during, { $keys->[0] => { running => 1, last => undef } }, 'while a task runs');
        is_deeply([ map { $store->runs->{$_}{last}{status} } @$keys ], [ 'ran', 'failed' ], 'and after, for two of one name');
        is($store->runs->{ $keys->[1] }{last}{error}, 'no', 'with the reason');
        local $ENV{LYN_ENV} = 'production';
        unlink "$dir/schedule.json";
        Lyn::Schedule->run_now(Lyn::Schedule->tasks->[0]);
        is_deeply($store->runs, {}, 'not in production');
        Lyn::Schedule->reset;
    });
};

subtest 'texts' => sub {
    my $T = 'Lyn::Text';
    is($T->chars($_->[0]), $_->[1], $_->[2]) for [ "caf\xe9", 'café', 'Latin-1' ], [ "caf\xc3\xa9", 'café', 'UTF-8 bytes' ], [ 'Ž', 'Ž', 'characters' ], [ '', '', 'none' ],
        [ "\xc3\xa9\xff", "é\x{FFFD}", 'broken UTF-8' ], [ "a\x{D800}b", "a\x{FFFD}b", 'half a surrogate pair' ], [ 12, '12', 'a number' ];
    is($T->chars(undef), undef, 'undef');
    ok(utf8::is_utf8($T->chars("caf\xe9")), 'marked as characters');
    my $began = Time::HiRes::time();
    is(length $T->chars("\xc3\xa9" . "\xff" x 2_000_000), 2_000_001, 'two million broken bytes');
    cmp_ok(Time::HiRes::time() - $began, '<', 5, 'in no time');
    is_deeply([ $T->start('aéé', 3) ], [ 'aé…', 1 ], 'the start of a text');
    is_deeply([ $T->start('aéé', 4) ], [ 'aé…', 1 ], 'not half a character');
    is_deeply([ $T->start('aéé', 5) ], [ 'aéé', 0 ], 'all of it');
    is_deeply([ $T->start(undef, 5) ], [ '', 0 ], 'nothing');
    is($T->cut('abcd', 3), 'abc…', 'cut');
    is($T->cut_bytes("🐎🐎", 5), '🐎…', 'cut by bytes');
    is($T->name_of($_->[0]), $_->[1], "an object's name: $_->[1]") for [ bless({}, 'A::B::Mailer'), 'Mailer' ], [ bless({}, 'A::__ANON__'), 'custom' ], [ {}, 'custom' ], [ undef, 'custom' ];
};

done_testing;
