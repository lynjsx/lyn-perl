use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempfile);
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use JSON::PP ();
use LynTest::App qw(app_dir slurp ask studio admin json);

use Lyn::Admin;
use Lyn::Auth;
use Lyn::Db;
use Lyn::Dev::PortInfo;
use Lyn::Dev::Ui;
use Lyn::Env;
use Lyn::Studio;

# Studio's and the Admin Console's pages are the files in lib/Lyn/Dev/ui, which every Lyn port serves unchanged: what is
# served is the file with only its placeholders filled in, and what differs between ports comes from the API.
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);

# Copied from lyn-php (src/Dev/ui, commit a04c1a2). A change of a page is made there first; this is the one place here
# that has the checksums.
my %HASHES = (
    'studio.html'          => '1af507295f019ce5d2013dccbcea52c4df0565350ab44c1b7bfd67b395355c7c',
    'studio-graph.js'      => '7fa92d536a4584e9d39c6a51505d993c2cf44e47338fc7f1133c532c4e035125',
    'admin.html'           => 'f9b534977f4673dbffa9e72bfd425f4fba7b3fb0e84acf7d586c30bf368269ec',
    'admin-login.html'     => '5220f7b6c6574481085bf999c6433bf12d7172de22af5c00d9eecd8f4c4ddc14',
    'admin-forbidden.html' => '0bed1b8ecdfe8ff33415ce8d042afc007ca486075eadeed1a5bd02b8ab32e16a',
);
my %PLACEHOLDERS = (
    'studio.html'          => ['__STUDIO_GRAPH_JS__'],
    'studio-graph.js'      => [],
    'admin.html'           => [qw(__ADMIN_PREFIX__ __ADMIN_TITLE__ __BASE_JSON__)],
    'admin-login.html'     => [qw(__ADMIN_PREFIX__ __ADMIN_TITLE__ __BASE_JSON__ __LOGIN_JSON__)],
    'admin-forbidden.html' => [qw(__ADMIN_TITLE__ __BASE_JSON__ __REASON__)],
);
my $UI = "$RealBin/../lib/Lyn/Dev/ui";

my @KEYS = qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_ADMIN_HOSTS LYN_ADMIN_PASSWORD LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_EMAIL LYN_ADMIN_USER LYN_STUDIO_HOSTS);
sub fresh (%o) {
    Lyn::Auth->reset; Lyn::Db->reset; Lyn::Env->reset_loaded; Lyn::Admin->reset;
    delete @ENV{@KEYS};
    $ENV{LYN_APP_SECRET} = 'shared-pages-test-secret-0123456789';
    my $dir = app_dir('lyn.json' => $o{config} // '{"name": "Shop"}', 'ui/pages/index.lynp' => "sub Home() { return <p>Hi</p>; }\n");
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    $app->admin(%{ $o{admin} }) if $o{admin};
    return $app;
}

# The file with the values in place of its placeholders, one after another as they come
sub filled ($name, %values) { return slurp("$UI/$name") =~ s/(__[A-Z][A-Z_]*[A-Z]__)/$values{$1} \/\/ die "no value for $1\n"/ger }

# is() for a page: only what is around the first difference
sub same ($got, $want, $what) {
    return pass($what) if $got eq $want;
    my $at = 0;
    $at++ while $at < length($got) && substr($got, $at, 1) eq substr($want, $at, 1);
    my $from = $at < 40 ? 0 : $at - 40;
    return is(substr($got, $from, 120), substr($want, $from, 120), "$what (from byte $from)") && fail($what);
}

subtest 'the files' => sub {
    opendir my $dh, $UI or die $!;
    is_deeply([ sort grep { !/\A\./ } readdir $dh ], [ sort keys %HASHES ], 'exactly these');
    for my $name (sort keys %HASHES) {
        my $text = slurp("$UI/$name");
        is(sha256_hex($text), $HASHES{$name}, "$name is lyn-php's");
        my %found = map { $_ => 1 } $text =~ /(__[A-Z][A-Z_]*[A-Z]__)/g;
        is_deeply([ sort keys %found ], $PLACEHOLDERS{$name}, "$name: its placeholders");
        is(Lyn::Dev::Ui->file($name), $text, "$name: read as it is");
    }
    is(eval { Lyn::Dev::Ui->file('none.html'); 1 }, undef, 'a file that is not there is an error');
    like($@, qr/Cannot read .*none\.html/, 'that names it');
};

subtest 'the pages as they are served' => sub {
    my $app = fresh();
    my $studio = ask($app, 'GET', '/_lyn/studio');
    is($studio->{status}, 200, 'Studio');
    same($studio->{body}, filled('studio.html', __STUDIO_GRAPH_JS__ => slurp("$UI/studio-graph.js")), 'is its file, with the graph put in');
    like($studio->{headers}{'content-type'}, qr{\Atext/html; ?charset=utf-8}i, 'as UTF-8');
    is($studio->{headers}{'cache-control'}, 'no-store', 'not kept');
    is($studio->{headers}{'x-content-type-options'}, 'nosniff', 'not guessed at');
    is($studio->{headers}{'x-frame-options'}, 'DENY', 'nor shown in the frame of another site');


    my %values = (__BASE_JSON__ => '"/_lyn/admin"', __ADMIN_TITLE__ => 'Shop Admin', __ADMIN_PREFIX__ => '/_lyn/admin');
    my $admin = ask($app, 'GET', '/_lyn/admin');
    is($admin->{status}, 200, 'the Admin Console');
    same($admin->{body}, filled('admin.html', %values), 'is its file');
    is($admin->{headers}{'x-frame-options'}, 'DENY', 'never in a frame');
    my $login = ask($app, 'GET', '/_lyn/admin/login');
    same($login->{body}, filled('admin-login.html', %values, __LOGIN_JSON__ => '{"devAccounts":[],"studioUrl":"/_lyn/studio"}'), 'so is the login page');

    $app = fresh(admin => { guard => sub ($req) { return 0 } });
    my $no = ask($app, 'GET', '/_lyn/admin');
    is($no->{status}, 403, 'and the page that says no');
    same($no->{body}, filled('admin-forbidden.html', %values, __REASON__ => 'Your request was rejected by the configured admin guard.'), 'is its file');
};

subtest 'values that look like something else' => sub {
    # A title that is markup, a script's end, a placeholder, and not all text
    my $app = fresh(config => "{\"name\": \"__BASE_JSON__ </script><b>&'\\\" \$1 \\\\1 Ü\"}");
    my $title = "__BASE_JSON__ &lt;/script&gt;&lt;b&gt;&amp;&#39;&quot; \$1 \\1 \xc3\x9c Admin";
    my %values = (__BASE_JSON__ => '"/_lyn/admin"', __ADMIN_TITLE__ => $title, __ADMIN_PREFIX__ => '/_lyn/admin');
    same(ask($app, 'GET', '/_lyn/admin')->{body}, filled('admin.html', %values), "a title is only ever a title: filled in once, escaped");
    is(json(ask($app, 'GET', '/_lyn/admin/api/schema', headers => { 'X-Lyn-Admin' => 1 }))->{title}, "__BASE_JSON__ </script><b>&'\" \$1 \\1 Ü Admin", 'and the API has it as it was written');

    is(Lyn::Dev::Ui->page('studio-graph.js'), slurp("$UI/studio-graph.js"), 'a page without values');
    my $json = Lyn::Dev::Ui->script_json({ a => "</script><!--&'\"\\\x{2028}\x{2029}\0é\x{1F600}", b => [ 1, undef, JSON::PP::true ], 'k"' => "\\\"" });
    is($json, "{\"a\":\"\\u003C/script\\u003E\\u003C!--\\u0026\\u0027\\u0022\\\\\\u2028\\u2029\\u0000\xc3\xa9\xf0\x9f\x98\x80\",\"b\":[1,null,true],\"k\\u0022\":\"\\\\\\u0022\"}", 'JSON for a script');
    is_deeply(JSON::PP->new->utf8->decode($json), { a => "</script><!--&'\"\\\x{2028}\x{2029}\0é\x{1F600}", b => [ 1, undef, JSON::PP::true ], 'k"' => "\\\"" }, 'means what it did');
    is(Lyn::Dev::Ui->script_json("a\x{D800}b"), "\"a\xef\xbf\xbdb\"", 'half a character becomes a replacement mark');
    my $bytes = Lyn::Dev::Ui->script_json({ name => "caf\xe9\xff" });
    ok(eval { JSON::PP->new->utf8->decode($bytes); 1 }, 'bytes that are no text are still JSON') or diag $@;
};

subtest 'what the pages ask the API for is there' => sub {
    my $app = fresh();
    my ($ov, $s) = (scalar studio($app, 'overview'), scalar admin($app, 'schema'));
    my ($studio, $admin) = map { slurp("$UI/$_") } qw(studio.html admin.html);
    is_deeply($ov->{framework}, $s->{framework}, 'both pages know which Lyn it is');
    is($ov->{framework}{$_->[0]}, $_->[1], "framework.$_->[0]") for [ id => 'lyn-perl' ], [ lang => 'perl' ], [ fileExt => '.lynp' ], [ runtime => 'Perl' ], [ componentsRepo => 'lynjsx/perl-components' ];
    is($ov->{framework}{runtimeVersion}, sprintf('%vd', $^V), 'framework.runtimeVersion');
    is(scalar @{ $ov->{features} }, 29, "all of Studio's 29 sections but workflows and traces, which Lyn Perl doesn't have");
    is(scalar @{ $s->{features} }, 8, "all of the console's 8");
    for ([ 'Studio', $studio, $ov ], [ 'the console', $admin, $s ]) {
        my ($what, $page, $answer) = @$_;
        my %has = map { $_ => 1 } @{ $answer->{features} };
        my %asks = map { $_ => 1 } $page =~ /data-f="([A-Za-z.]+)"/g;
        delete @asks{qw(activity.workflows activity.traces)};
        is_deeply([ grep { !$has{$_} } sort keys %asks ], [], "$what: every section it can show");
        my %texts = map { $_ => 1 } $page =~ /\bT\('([A-Za-z]+)'\)/g;
        delete @texts{qw(workflowsEmpty tracesEmpty)};
        ok(scalar keys %texts, "$what has texts of the port's own");
        is_deeply([ grep { !defined $answer->{text}{$_} } sort keys %texts ], [], "$what: each is there");
        is_deeply([ grep { $answer->{text}{$_} =~ /[\x80-\x{ff}]{2}/ } sort keys %{ $answer->{text} } ], [], "$what: and is text, encoded once");
        is_deeply([ grep { $answer->{text}{$_} =~ /\bphp\b|::class|#\[|bootstrap|npm |gem / } sort keys %{ $answer->{text} } ], [], "$what: about Perl");
    }
};

subtest 'the scripts are JavaScript' => sub {
    plan skip_all => 'node is not available' if system('node --version >/dev/null 2>&1') != 0;
    my $app = fresh();
    my %pages = (studio => ask($app, 'GET', '/_lyn/studio')->{body}, admin => ask($app, 'GET', '/_lyn/admin')->{body}, login => ask($app, 'GET', '/_lyn/admin/login')->{body});
    $pages{forbidden} = Lyn::Dev::Ui->page('admin-forbidden.html', __BASE_JSON__ => Lyn::Dev::Ui->script_json("/a'\"</script>"), __ADMIN_TITLE__ => 'x', __REASON__ => 'y');
    for my $name (sort keys %pages) {
        my @scripts = $pages{$name} =~ m{<script>(.*?)</script>}gs;
        ok(scalar @scripts, "$name has a script");
        for my $n (0 .. $#scripts) {
            my ($fh, $path) = tempfile(SUFFIX => '.js', UNLINK => 1);
            binmode $fh;
            print {$fh} $scripts[$n];
            close $fh;
            my $out = qx(node --check "$path" 2>&1);
            is($?, 0, "$name, script $n") or diag $out;
        }
    }
};

done_testing;
