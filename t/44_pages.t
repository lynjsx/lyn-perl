use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use File::Temp qw(tempdir);
use JSON::PP ();
use LynTest::App qw(spew slurp studio admin have_sqlite);
use LynTest::Shop;

# The pages of Studio and the Admin Console as a person uses them, with what Lyn Perl really answers. The pages and the
# cases (t/js/pages: pages.js, access.js and activity.js, which use the small DOM of dom.js) are lyn-php's, unchanged, so
# the app here has the same things in it. smoke.js, also lyn-php's, opens every view with the answers of this app and of
# one with nothing in it. activity.js and smoke.js run once more in jsdom, which reads and writes HTML the way a browser
# does: `npm ci --ignore-scripts` brings it, and CI has it.
plan skip_all => 'sqlite3 CLI not available' unless have_sqlite();
plan skip_all => 'node is not available' if !$ENV{CI} && system('node --version >/dev/null 2>&1') != 0;
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);

my $JS   = "$RealBin/js/pages";
my $UI   = "$RealBin/../lib/Lyn/Dev/ui";
my $DIR  = tempdir(CLEANUP => 1);
my $HAVE = -d "$RealBin/../node_modules/jsdom";
ok($HAVE, 'CI has jsdom (npm ci --ignore-scripts)') if $ENV{CI};
diag 'Not run with jsdom: npm ci --ignore-scripts' unless $HAVE;

sub copy ($data) { return JSON::PP->new->decode(JSON::PP->new->encode($data)) }
sub write_answers ($data) { return spew("$DIR/answers.json", JSON::PP->new->utf8->encode($data)) }

# The names of a file's cases
sub cases ($file) {
    my @names = slurp("$JS/$file") =~ /^ {2,4}async (\w+)\(\) \{$/gm;
    cmp_ok(scalar @names, '>', 10, "$file has its cases");
    return @names;
}

sub run_pages ($file, $dom, $only, @names) {
    local $ENV{LYN_TEST_DOM} = $dom if $dom;
    open(my $out, '-|', 'node', "$JS/pages.js", $UI, $file, $only // ()) or die $!;
    my %seen;
    while (my $line = <$out>) {
        my $case = eval { JSON::PP->new->utf8->decode($line) } // { name => 'its output', message => $line };
        $seen{ $case->{name} } = 1;
        ok($case->{ok}, ($dom ? 'jsdom: ' : '') . $case->{name}) or diag $case->{message};
    }
    close $out;
    is_deeply([ sort keys %seen ], [ sort @names ], 'every case ran');
}

# (exit code, how many views, what it said)
sub smoke ($data, $dom = undef) {
    local $ENV{LYN_TEST_DOM} = $dom if $dom;
    my $file = write_answers($data);
    open(my $out, '-|', 'node', "$JS/smoke.js", $file, $UI) or die $!;
    my $said = do { local $/; <$out> };
    close $out;
    return ($? >> 8, $said =~ /^([0-9]+) views, nothing wrong$/m ? $1 : 0, $said);
}

# What the pages can show and Lyn Perl has no way to say (a channel's {id}, an event's name, a task's description and time
# zone) or this app doesn't do (a mail with copies). The cases look for them, so they are put in, as the API's document
# describes them.
sub complete ($all) {
    my $studio = copy($all)->{studio};
    $_->{name} = 'orders:{id}' for grep { $_->{name} eq 'orders:*' } @{ $studio->{live}{channels} };
    $_->{event} = 'finished' for grep { $_->{channel} eq 'job:17' } @{ $studio->{live}{events} };
    @{ $studio->{schedules}{tasks}[0] }{qw(description timezone)} = ('Old <files> go', 'Asia/Tokyo');
    for my $mail (grep { defined $_->{html} } map { $studio->{$_} } grep { m{\Amail/message} } keys %$studio) {
        @$mail{qw(cc bcc recipients)} = (['cy@example.com'], ['di@example.com'], 4);
        $_->{recipients} = 4 for grep { $_->{id} eq $mail->{id} } @{ $studio->{mail}{messages} };
        $_->{transport} = 'memory' for $mail;
    }
    $_->{transport} = 'custom' for grep { $_->{transport} eq 'Down' } @{ $studio->{mail}{messages} };
    # (a case takes any "()" on the page for a namespace that is missing; the label here is `auth();`)
    $studio->{overview}{text}{crudAuthLabel} =~ s/\(\)//;
    # (each compiler has its own words for this)
    $_->{message} =~ s/Unclosed JSX tag <div>/<div> is never closed:/ for @{ $studio->{diagnostics}{problems} };
    return { %$all, studio => $studio };
}

my $all = LynTest::Shop->answers;
unlike(JSON::PP->new->utf8->encode($all), qr/S3cr/, 'no password in any answer');

subtest 'the pages as a person uses them' => sub {
    my $file     = write_answers(complete($all));
    my @activity = cases('activity.js');
    run_pages($file, undef, undef, cases('pages.js'), cases('access.js'), @activity);
    run_pages($file, './jsdom.js', 'activity', @activity) if $HAVE;
};

# No script error, no "undefined" or "null" where a person reads, no answer that is missing
subtest 'every view opens' => sub {
    for my $dom (undef, $HAVE ? './jsdom.js' : ()) {
        my ($code, $views, $said) = smoke($all, $dom);
        is($code, 0, 'an app with everything') or diag $said;
        cmp_ok($views, '>=', 85, 'and all its views');
    }
    my $less = copy($all);
    delete $less->{studio}{mail};
    my ($code, undef, $said) = smoke($less);
    is($code, 1, 'an answer that is missing is found');
    like($said, qr{studio activity/mail: there is no answer for mail}, 'and named');
};

subtest 'every view of an app with nothing' => sub {
    my $file = "$DIR/empty.sqlite3";
    for my $database (undef, $file) {
        spew($file, '');
        my ($answers, $app) = LynTest::Shop->nothing($database);
        is(-s $file, 0, 'reading wrote nothing into the database');
        is_deeply([ glob "$DIR/empty*" ], [$file], 'nor beside it');
        for my $dom (undef, $HAVE ? './jsdom.js' : ()) {
            my ($code, $views, $said) = smoke($answers, $dom);
            is($code, 0, defined $database ? 'an empty database' : 'no database') or diag $said;
            cmp_ok($views, '>=', 50, 'and all its views');
        }
        is((studio($app, 'db/rows?table=users'))[0], defined $database ? 404 : 400, 'no table');
        is((studio($app, 'mail/message?id=1'))[0], 404, 'no mail');
        is((admin($app, 'rbac/inspect?userId=1&check=a.b'))[0], 404, 'no user');
    }
};

LynTest::Shop->clear;
done_testing;
