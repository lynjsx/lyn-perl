use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Cwd qw(abs_path);
use Encode ();
use File::Find ();
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin qw($RealBin);
use Test::More;
use lib "$RealBin/lib", "$RealBin/../lib";
use LynTest::App qw(spew slurp ask quietly);

use Lyn::Cli;
use Lyn::Config;
use Lyn::Dev::ActivityStore;
use Lyn::Http::App;
use Lyn::Project;

# `lynp clear` never deletes the app or somebody else's files, whatever folder lyn.json's "cache" names.
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_DEV_SECRET_FILE)};
$ENV{LYN_APP_SECRET} = 'clear-test-secret-0123456789-0123456789';
my $TMP  = abs_path(File::Spec->tmpdir);
my $TASK = '0123456789' x 4;

# A throwaway app in <a new temporary folder>/outer/app, with a folder `outside` beside it: the app's folder, and the box
sub app ($cache = undef, $database = 'data/app.sqlite') {
    my $box = abs_path(tempdir(CLEANUP => 1, DIR => $TMP));
    die "'$box' isn't in the temporary folder" unless length($TMP) > 1 && index($box, "$TMP/") == 0;
    my $app   = "$box/outer/app";
    my %files = (
        'ui/pages/index.lynp' => "sub Home() { return <p>home</p>; }\n", 'ui/components/B.lynp' => "sub B() { return <b>b</b>; }\n",
        'public/style.css' => 'p {}', 'data/app.sqlite' => '', 'database/migrations/.gitkeep' => '', 'app/rules.txt' => '', 'storage/up.txt' => 'an upload',
        '.git/HEAD' => 'ref', '.env' => '', 'studio/mail/welcome.json' => '{}',
    );
    spew("$app/$_", $files{$_}) for keys %files;
    spew("$box/outside/precious.txt", 'precious');
    set_cache($app, $cache, $database);
    return ($app, $box);
}

sub set_cache ($app, $cache, $database = 'data/app.sqlite') {
    spew("$app/lyn.json", JSON::PP->new->utf8->canonical->encode({ sources => ['ui'], database => $database, defined $cache ? (cache => $cache) : () }));
}

# Everything in the box, with what is in the files
sub all ($box) {
    my %all;
    File::Find::find({ no_chdir => 1, wanted => sub {
        my $path = $File::Find::name;
        $all{ substr $path, length $box } = -l $path ? '-> ' . readlink $path : -d _ ? 'folder' : slurp($path);
    } }, $box);
    return \%all;
}

# (exit code, what was said); an error is on STDERR
sub lynp (@args) {
    my $err = '';
    my ($code, $out) = do {
        open my $saved, '>&', \*STDERR or die $!;
        my $file = File::Temp->new;
        open STDERR, '>', "$file" or die $!;
        my @got = quietly(sub { Lyn::Cli->main(@args) });
        open STDERR, '>&', $saved or die $!;
        $err = slurp("$file") . $got[2];
        @got[ 0, 1 ];
    };
    is($code ? length $out : length $err, 0, 'errors, and only they, go to STDERR') or diag $out, $err;
    return ($code, "$out$err" =~ s/\s+\z//r);
}

# Lyn's files, as `lynp cache`, Studio and the store of online components leave them
sub fill ($app) {
    is((lynp('cache', $app))[0], 0, 'lynp cache');
    my $path  = Lyn::Config->load($app)->cache_dir;
    Lyn::Env->built(0);    # Studio is used with `lynp serve`, which is development, after a build too
    my $store = Lyn::Dev::ActivityStore->new($path)->start;
    $store->add_mail({ at => time, from => 'b@example.com', to => ['a@example.com'], cc => [], bcc => [], headers => [], attachments => [], subject => 'Hi', text => 'x', html => '', transport => 'log', status => 'logged' });
    $store->run_ended($store->run_started($TASK), 'ran', 1, undef, [$TASK]);
    $store->run_started($TASK);
    spew("$path/$_", '{}') for 'remote-ui-' . 'a' x 64 . '.json', 'studio-profiler.jsonl', 'dev-secret';
    ok(-e "$path/$_", "$_ is there") for qw(studio/on.json studio/runs studio/schedule.json studio/schedule.lock);
    is(scalar(@{ $store->mails }), 1, 'a mail is there') or diag explain $store->mails;
}

subtest 'a folder with something of the app is refused' => sub {
    my ($app, $box) = app();
    my $refused = sub ($cache, $holds) {
        set_cache($app, $cache);
        my $before = all($box);
        is_deeply([ lynp('clear', $app) ], [ 1, qq{lyn.json's "cache" is $cache, which holds $holds: nothing was deleted} ], "$cache is refused");
        is_deeply(all($box), $before, 'and every file is there');
        ok(!eval { Lyn::Project->new(Lyn::Config->load($app))->clear_cache; 1 }, 'clear_cache refuses it too');
        is_deeply(all($box), $before, 'with every file there');
    };
    $refused->($_, 'the app itself') for '.', './', '..', '../..', 'ui/..', $app;
    my @own = (ui => 'ui', 'ui/pages/..' => 'ui', public => 'public', data => 'data/app.sqlite', 'data/app.sqlite' => 'data/app.sqlite', app => 'app',
        database => 'database/migrations', 'database/migrations' => 'database/migrations', storage => 'storage', '.git' => '.git', 'lyn.json' => 'lyn.json');
    while (my ($cache, $held) = splice @own, 0, 2) { $refused->($cache, "the app's $held") }
    $refused->('UI', q{the app's ui}) if -e "$app/UI";    # (upper and lower case are the same here)
    symlink $app, "$box/outer/link" or die $!;
    $refused->('../link', 'the app itself');
    symlink "$app/ui", "$app/sources" or die $!;
    $refused->('sources', q{the app's ui});

    ($app, $box) = app(undef, '.lyn-cache/app.sqlite');    # (a database that doesn't exist yet)
    spew("$app/.lyn-cache/other.txt", 'x');
    my $before = all($box);
    is_deeply([ lynp('clear', $app) ], [ 1, q{lyn.json's "cache" is .lyn-cache, which holds the app's .lyn-cache/app.sqlite: nothing was deleted} ], 'a database in .lyn-cache');
    is_deeply(all($box), $before, 'stays');
};

subtest 'of another folder only Lyn\'s files go' => sub {
    for my $cache ('tmp/lyn', '../shared', 'storage/cache', 'ui/cache', 'tmp/é ü') {
        my ($app, $box) = app($cache);
        my $before = all($box);
        fill($app);
        my $path = "$app/$cache";
        my ($code, $said) = lynp('clear', $app);
        is_deeply([ $code, Encode::decode('UTF-8', $said) ], [ 0, "Cleared cache at $path" ], $cache);
        my $after = all($box);
        delete $after->{'/outer/app/tmp'};
        is_deeply($after, $before, 'as before');
        my $bytes = Encode::encode('UTF-8', $path);
        spew("$bytes/$_", 'theirs') for 'README.txt', 'Budget/2026.txt', 'studio/plan.json', 'studio/mail/letter.json', 'Lyn_Compiled.pm';
        $before = all($box);
        fill($app);
        like((lynp('clear', $app))[1], qr/\(files that aren't Lyn's stay\)\z/, 'others stay');
        is_deeply(all($box), $before, 'all of them');
    }
};

subtest '.lyn-cache goes whole, and the app still runs' => sub {
    my ($app, $box) = app();
    my $before = all($box);
    is_deeply([ lynp('clear', $app) ], [ 0, "Cleared cache at $app/.lyn-cache" ], 'without a cache folder');
    is_deeply(all($box), $before, 'nothing happens');
    fill($app);
    spew("$app/.lyn-cache/store/x.json", '{}');
    is_deeply([ lynp('clear', $app) ], [ 0, "Cleared cache at $app/.lyn-cache" ], 'the default');
    is_deeply(all($box), $before, 'it is gone, and nothing else');
    like(ask(Lyn::Http::App->from_dir($app), GET => '/')->{body}, qr/home/, 'the app runs');
};

subtest 'links are not followed' => sub {
    for my $cache ('.lyn-cache', 'tmp/lyn') {
        my ($app, $box) = app($cache);
        my $mail = spew("$box/outside/mail/1700000000000000-0a1b2c3d.json", 'theirs');
        make_path("$app/$cache/sub");
        symlink "$box/$_->[0]", "$app/$cache/$_->[1]" or die $! for [ outside => 'sub/link' ], [ outside => 'studio' ], [ nothing => 'nowhere' ];
        is((lynp('clear', $app))[0], 0, "links in $cache");
        is(slurp("$box/outside/precious.txt") . slurp($mail), 'precioustheirs', 'what they lead to stays');
        ok(!-e "$app/$cache", 'and it is gone') if $cache eq '.lyn-cache';
    }
    for my $real ('outside', 'outside/.lyn-cache') {
        my ($app, $box) = app('tmp');
        make_path("$box/$real");
        symlink "$box/$real", "$app/tmp" or die $!;
        my $before = all($box);
        fill($app);
        is((lynp('clear', $app))[0], 0, "a cache folder that is a link to $real");
        is_deeply(all($box), $before, 'stays, without Lyn\'s files');
    }
};

subtest 'what can\'t be deleted is named' => sub {
    my ($app) = app('notes.txt');
    spew("$app/notes.txt", 'mine');
    is_deeply([ lynp('clear', $app) ], [ 1, q{lyn.json's "cache" is notes.txt, which isn't a folder: nothing was deleted} ], 'a file');
    is(slurp("$app/notes.txt"), 'mine', 'stays');
    plan skip_all => 'root writes anywhere' if !$>;
    ($app) = app();
    spew("$app/.lyn-cache/$_", 'x') for 'locked/a.txt', 'free.txt';
    chmod 0500, "$app/.lyn-cache/locked";
    is_deeply([ lynp('clear', $app) ], [ 1, "Couldn't delete $app/.lyn-cache/locked/a.txt" ], 'a file in a folder that nobody may write to');
    chmod 0700, "$app/.lyn-cache/locked";
    ok(!-e "$app/.lyn-cache/free.txt", 'the rest is gone');
};

subtest 'nothing else deletes the app\'s files' => sub {
    my ($app, $box) = app('.');
    my $before = all($box);
    fill($app);
    Lyn::Dev::ActivityStore->new($app)->clear_mails;    # with "cache": "." the app may have a studio/mail/ too
    my $after = all($box);
    is_deeply({ map { $_ => $after->{$_} } keys %$before }, $before, 'they stay');
    is_deeply([ grep { m{/studio/mail/} } sort keys %$after ], ['/outer/app/studio/mail/welcome.json'], 'and Lyn\'s mails are gone');
};

done_testing;
