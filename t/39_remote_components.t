use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use Encode ();
use IO::Socket::INET;
use IPC::Open3 qw(open3);
use JSON::PP ();
use MIME::Base64 ();
use Time::HiRes ();
use LynTest::App qw(app_dir spew slurp ask studio json quietly);
use LynTest::Shapes;

use Lyn::Auth;
use Lyn::Env;
use Lyn::Ui::DemoProcess;
use Lyn::Ui::RemoteDemo;
use Lyn::Ui::RemoteRegistry;
use Lyn::Ui::UiKit;

$ENV{TMPDIR} = tempdir(CLEANUP => 1);    # (the locks of demos are kept there)

is($Lyn::Ui::RemoteDemo::SECONDS, 10, 'how long a demo may take');
# (Devel::Cover writes all it has measured before each exec, which takes some seconds on a slow computer)
$Lyn::Ui::RemoteDemo::SECONDS = 120 if ($ENV{HARNESS_PERL_SWITCHES} // '') =~ /Devel::Cover/;

# Components of a GitHub repository in Studio's UI Kit tab: listed, looked at, tried and installed. The answers of GitHub
# come from here; a component and its demo are somebody else's code.
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'remote-components-test-secret-0123456789';
my ($T, $F) = (JSON::PP::true, JSON::PP::false);
my $R = 'Lyn::Ui::RemoteRegistry';
my ($C1, $C2) = ('a1' x 20, 'b2' x 20);

# ---- GitHub: %GITHUB is path => bytes at each commit, $BRANCH what main points to
my (%GITHUB, $BRANCH, @ASKED, %ANSWER);
$Lyn::Ui::RemoteRegistry::FETCHER = sub ($url) {
    push @ASKED, $url;
    for my $part (sort keys %ANSWER) { return { %{ $ANSWER{$part} } } if index($url, $part) >= 0 }
    if ($url =~ m{\Ahttps://api\.github\.com/repos/([^/]+/[^/]+)/commits/(.+)\z}) {
        return { status => 404, body => '{}' } unless $1 eq 'acme/ui' || $1 eq 'lynjsx/perl-components';
        return { status => 422, body => '{}' } unless $2 eq 'main';
        return { status => 200, body => qq({"sha": "$BRANCH"}) };
    }
    if ($url =~ m{\Ahttps://api\.github\.com/repos/[^/]+/[^/]+/git/trees/(\w+)\?recursive=1\z}) {
        my @tree = map { { path => Encode::decode('UTF-8', $_), type => 'blob' } } sort keys %{ $GITHUB{$1} };
        return { status => 200, body => JSON::PP->new->utf8->encode({ tree => [ @tree, { path => 'components', type => 'tree' }, 'junk', { type => 'blob' } ] }) };
    }
    if ($url =~ m{\Ahttps://raw\.githubusercontent\.com/[^/]+/[^/]+/(\w+)/(.+)\z}) {
        my ($commit, $path) = ($1, $2 =~ s/%([0-9A-F]{2})/chr hex $1/ger);
        my $file = $GITHUB{$commit}{$path};
        return defined $file ? { status => 200, body => $file } : { status => 404, body => 'Not Found' };
    }
    return { status => 599, body => "asked for $url\n" };
};

my $BOX  = "sub Box(\$title = 'a') { return <b class=\"box\">{\$title} ✓</b>; }\n";
my $DEMO = "sub Demo() { my \$n = state(1); return <div><button onClick={sub { \$n = \$n + 1; }}>{\$n}</button><Box title=\"Ünï 😀 </script>\" /></div>; }\n";
sub fresh () {
    $R->reset;
    Lyn::Auth->reset;
    (@ASKED, %ANSWER) = ();
    $BRANCH = $C1;
    %GITHUB = ($C1 => {
        'README.md' => "# x\n",
        'components/Data/Box/component/Box.lynp' => Encode::encode_utf8($BOX),
        'components/Data/Box/demo/Demo.lynp'     => Encode::encode_utf8($DEMO),
        'components/Data/Box/docs/README.md'     => Encode::encode_utf8("# Бокс\n<script>alert(1)</script>\n"),
        'components/Data/Box/preview/box.png'    => 'png',
        'components/Data/Box/preview/box.exe'    => 'exe',
        'components/form-parts/Field/component/Field.lyn-ui.json' => Encode::encode_utf8(JSON::PP->new->encode({ schema => 'lyn-ui/v1', lang => 'lynp', name => 'Field', version => '2.0.0', source => "sub Field() { return <i>é</i>; }\n" })),
        'loose/Chip.lynp' => "sub Chip() { return <u>c</u>; }\n",
        'components/Data/Only/docs/README.md' => 'no component',
    });
    my $dir = app_dir('lyn.json' => '{"name": "A"}', 'ui/pages/index.lynp' => "sub Home() { return <p>Hi</p>; }\n");
    return (Lyn::Http::App->from_dir($dir, dev => 1), $dir);
}
sub right ($app, $action, $body = undef) {
    my ($status, $data, $res) = studio($app, $action, $body);
    is($status, 200, "$action answers") or diag $res->{body};
    is_deeply(LynTest::Shapes->problems($action =~ s/\?.*//r, $data), [], "$action: the names and types of the contract");
    return $data;
}
sub refused ($app, $action, $body, $status, $like) {
    my ($got, $data, $res) = studio($app, $action, $body);
    is($got, $status, "$action refused with $status") or diag $res->{body};
    like(ref $data eq 'HASH' ? $data->{error} : $res->{body}, $like, 'that says why');
    return;
}

subtest 'a repository by its folders' => sub {
    my ($app) = fresh();
    my $r = right($app, 'ui/remote?repo=acme/ui');
    is_deeply([ @$r{qw(repo branch commit source empty cached)} ], [ 'acme/ui', 'main', $C1, 'github-tree', $F, $F ], 'where it is from');
    is_deeply([ map { "$_->{category}/$_->{name} $_->{kind}" } @{ $r->{items} } ], [ 'Data/Box lyn', 'Form Parts/Field bundle', 'Loose/Chip lyn' ], 'its components') or diag explain $r->{items};
    my $box = $r->{items}[0];
    is_deeply([ @$box{qw(file demo docs faq image imageUrl author)} ], [ (map { "components/Data/Box/$_" } qw(component/Box.lynp demo/Demo.lynp docs/README.md)), undef, 'components/Data/Box/preview/box.png',
        "https://raw.githubusercontent.com/acme/ui/$C1/components/Data/Box/preview/box.png", 'acme' ], 'with what belongs to them, at that commit');
    is_deeply($r->{categories}, [ 'Data', 'Form Parts', 'Loose' ], 'categories');
    my $asked = @ASKED;
    is(right($app, 'ui/remote?repo=acme/ui')->{cached}, $T, 'a second look comes from the cache');
    is(scalar @ASKED, $asked, 'without asking GitHub');
    $BRANCH = $C2;
    $GITHUB{$C2} = { 'Chip.lynp' => "sub Chip() { return <u>2</u>; }\n" };
    is(right($app, 'ui/remote?repo=acme/ui')->{commit}, $C1, 'for five minutes');
    $R->reset;
    $r = right($app, 'ui/remote?repo=acme/ui&refresh=1');
    is_deeply([ $r->{commit}, $r->{cached}, map { $_->{name} } @{ $r->{items} } ], [ $C2, $F, 'Chip' ], 'or until asked again');
    is(right($app, "ui/remote?repo=acme/ui&branch=$C1")->{commit}, $C1, 'a commit as the branch');
    is(right($app, 'ui/remote')->{repo}, 'lynjsx/perl-components', "Lyn's own repository unless another is named");
};

subtest 'a repository with a registry.json' => sub {
    my ($app) = fresh();
    $GITHUB{$C1}{'registry.json'} = JSON::PP->new->utf8->encode({ schema => 'lyn-registry/v1', components => [
        { name => 'Бокс </script>', version => 3, description => "a\nb", category => 'Дата', tags => [ 'A', { x => 1 }, '', 'a' ], file => '/components/Data/Box/component/Box.lynp', demo => 'components/Data/Box/demo/Demo.lynp',
            contributor => { name => 'Ada', website => 'https://example.com/a?b#c', date => '2026-01-02' }, image => 'x/y z#1.png' },
        { file => 'Chip.lynp', website => 'javascript:alert(1)', image => '../../x.png', demo => '../demo.lynp', docs => 'a/../x.md', tags => 'no list', contributor => 'text', category => [] },
        { file => 'Two.lynp', website => "https://a.test/\"onclick=x", faq => 'faq.exe' },
        { file => $_ }, map({ { file => $_ } } '../up.lynp', 'a/../../up.lynp', '/etc/passwd', 'x.php', "a\0.lynp", 'a\\b.lynp', '', undef, ['a.lynp'], 5), 'junk', undef, [], 7,
    ] }) for 'Last.lyn-ui.json';
    my $r = right($app, 'ui/remote?repo=acme/ui');
    is($r->{source}, 'registry.json', 'its own list');
    is_deeply([ map { $_->{file} } @{ $r->{items} } ], [ 'components/Data/Box/component/Box.lynp', 'Chip.lynp', 'Two.lynp', 'Last.lyn-ui.json' ], 'only files that can be components');
    my ($box, $chip, $two) = @{ $r->{items} };
    is_deeply([ @$box{qw(name version category author website contributedAt tags)} ], [ 'Бокс </script>', '3', 'Дата', 'Ada', 'https://example.com/a?b#c', '2026-01-02', [ 'A', 'a' ] ], 'as it says');
    is($box->{imageUrl}, "https://raw.githubusercontent.com/acme/ui/$C1/x/y%20z%231.png", 'an address with odd characters stays one');
    is_deeply([ @$chip{qw(name version category author website demo docs image imageUrl tags)} ], [ 'Chip', '1.0.0', 'General', 'acme', undef, undef, undef, undef, undef, [] ], 'what is missing, or no text, or somewhere else, is left out');
    is_deeply([ @$two{qw(website faq)} ], [ undef, undef ], 'a website is an http address and nothing more');
    is_deeply($r->{tags}, ['a'], 'tags in one case');
    for my $junk ('{"components": "x"}', '[]', '{}', '{"components": {"a": 1}}') {
        ($app) = fresh();
        $GITHUB{$C1}{'registry.json'} = $junk;
        is_deeply(right($app, 'ui/remote?repo=acme/ui')->{items}, [], "a registry with nothing in it: $junk");
    }
    for my $junk ('not JSON', '"text"', "\xff\xfe", '[' x 100) {
        ($app) = fresh();
        $GITHUB{$C1}{'registry.json'} = $junk;
        is(right($app, 'ui/remote?repo=acme/ui')->{source}, 'github-tree', 'one that is junk is as if it were not there');
    }
};

subtest 'nothing there, and GitHub in trouble' => sub {
    my ($app) = fresh();
    my $r = right($app, 'ui/remote?repo=acme/none');
    is_deeply([ @$r{qw(commit empty items)} ], [ undef, $T, [] ], 'no such repository');
    is(right($app, 'ui/remote?repo=acme/ui&branch=none')->{empty}, $T, 'no such branch');
    $GITHUB{$C1} = {};
    is(right($app, 'ui/remote?repo=acme/ui')->{empty}, $T, 'an empty one');
    $ANSWER{'/commits/'} = { status => 409, body => '{}' };
    $R->reset;
    is(right($app, 'ui/remote?repo=acme/ui&refresh=1')->{commit}, undef, 'one without a commit');
    for my $case (
        [ { status => 403, body => '{"message": "API rate limit exceeded for 1.2.3.4"}' }, qr/limit for requests without an account is used up/ ],
        [ { status => 429, body => '' }, qr/limit for requests/ ], [ { status => 403, body => 'x' }, qr/HTTP 403/ ],
        [ { status => 500, body => '<html>' }, qr/HTTP 500/ ], [ { status => 301, body => '' }, qr/has moved on GitHub/ ],
        [ { status => 200, body => '<html>' }, qr/Could not resolve/ ], [ { status => 200, body => '{"sha": "main"}' }, qr/Could not resolve/ ], [ { status => 200, body => '{"sha": ["x"]}' }, qr/Could not resolve/ ], [ { status => 200, body => '[]' }, qr/Could not resolve/ ],
    ) {
        my ($app) = fresh();
        $ANSWER{'/commits/'} = $case->[0];
        my ($status, $data) = studio($app, 'ui/remote?repo=acme/ui');
        ok($status >= 400 && $status < 600, "GitHub answers $case->[0]{status} $case->[0]{body}: $status");
        like($data->{error}, $case->[1], 'and Studio says so');
        unlike($data->{error}, qr/ at \S+ line \d/, 'without a line of Lyn');
    }
    for my $case ([ { status => 500, body => '' }, qr/HTTP 500/ ], [ { status => 200, body => '{"tree": 5}' }, qr/isn't a list of files/ ], [ { status => 200, body => 'junk' }, qr/isn't a list of files/ ]) {
        my ($app) = fresh();
        $ANSWER{'/git/trees/'} = $case->[0];
        like(scalar(studio($app, 'ui/remote?repo=acme/ui'))->{error}, $case->[1], "a list of files that is none: $case->[0]{body}");
    }
    ($app) = fresh();
    $ANSWER{'/git/trees/'} = { status => 404, body => '' };
    is(right($app, 'ui/remote?repo=acme/ui')->{empty}, $T, 'no files');
    refused($app, "ui/remote?repo=$_", undef, 500, qr/Invalid GitHub repository/) for 'a', 'a/b/c', 'a/..', '../a', 'a/b%3Fx', 'https://evil.test', 'a%20b/c', '-%0Ax/y', "%D1%8F/b";
    refused($app, "ui/remote?repo=acme/ui&branch=$_", undef, 500, qr/Invalid branch/) for 'a..b', '../../x', 'a%20b', 'a%3Fb', '%00';
    is(scalar(grep { !m{\Ahttps://(?:api\.github\.com|raw\.githubusercontent\.com)/} } @ASKED), 0, 'only GitHub is ever asked');

    # A cache nobody can write to, or with junk in it, only means asking again
    ($app, my $dir) = fresh();
    right($app, 'ui/remote?repo=acme/ui');
    my ($cache) = glob "$dir/.lyn-cache/remote-ui-*.json";
    spew($cache, 'junk');
    is(right($app, 'ui/remote?repo=acme/ui')->{cached}, $F, 'a broken cache');
    SKIP: {
        skip 'this user may write everywhere', 2 if $> == 0;
        unlink $cache;
        chmod 0555, "$dir/.lyn-cache";
        is(scalar @{ right($app, 'ui/remote?repo=acme/ui')->{items} }, 3, 'a cache folder that can not be written to');
        chmod 0755, "$dir/.lyn-cache";
    }
};

subtest 'a look at a file' => sub {
    my ($app) = fresh();
    my $p = right($app, 'ui/remote/preview?repo=acme/ui&file=components/Data/Box/component/Box.lynp');
    is($p->{source}, $BOX, 'its text');
    is_deeply([ @$p{qw(kind bundle commit sha256)} ], [ 'lyn', undef, $C1, sha256_hex(Encode::encode_utf8($BOX)) ], 'and what it is');
    $p = right($app, 'ui/remote/preview?repo=acme/ui&file=components/Data/Box/docs/README.md');
    is_deeply([ @$p{qw(kind source)} ], [ 'markdown', "# Бокс\n<script>alert(1)</script>\n" ], 'a text');
    $p = right($app, 'ui/remote/preview?repo=acme/ui&file=components/form-parts/Field/component/Field.lyn-ui.json');
    is_deeply([ @$p{qw(kind source)}, $p->{bundle}{version} ], [ 'bundle', "sub Field() { return <i>é</i>; }\n", '2.0.0' ], 'a bundle: its source');
    refused($app, 'ui/remote/preview?repo=acme/ui', undef, 400, qr/required/);
    for my $file ('../secret.lynp', 'a/../../b.lynp', '.env', 'x.pl', 'a%5Cb.lynp', 'a%00.lynp') {
        my ($status, $data) = studio($app, "ui/remote/preview?repo=acme/ui&file=$file");
        ok($status >= 400 && $data->{error} =~ /Invalid remote component file path/, "no file of a library: $file");
    }
    my ($status, $data) = studio($app, 'ui/remote/preview?repo=acme/ui&file=None.lynp');
    like($data->{error}, qr/Could not fetch None\.lynp from acme\/ui \(HTTP 404\)/, 'one that is not there');
    like(scalar(studio($app, 'ui/remote/preview?repo=acme/ui&branch=nope&file=Box.lynp'))->{error}, qr/no branch or commit 'nope'/, 'nor the branch');

    # raw.githubusercontent.com down: the API has the same file
    $ANSWER{'raw.githubusercontent.com'} = { status => 503, body => '' };
    $ANSWER{'/contents/'} = { status => 200, body => JSON::PP->new->utf8->encode({ encoding => 'base64', content => MIME::Base64::encode_base64(Encode::encode_utf8($BOX)) }) };
    is(right($app, 'ui/remote/preview?repo=acme/ui&file=components/Data/Box/component/Box.lynp')->{source}, $BOX, 'a file by the other way');
    like($ASKED[-1], qr{/contents/components/Data/Box/component/Box\.lynp\?ref=$C1\z}, 'at the same commit');
    for my $junk ('{"content": "AAAA", "encoding": "none"}', '[]', 'junk') {
        $ANSWER{'/contents/'}{body} = $junk;
        like(scalar(studio($app, 'ui/remote/preview?repo=acme/ui&file=components/Data/Box/component/Box.lynp'))->{error}, qr/HTTP 503/, 'or not at all');
    }
    delete @ANSWER{ keys %ANSWER };
    $GITHUB{$C1}{'Bad.lynp'} = "sub Bad() { \xff\xfe }";
    is(right($app, 'ui/remote/preview?repo=acme/ui&file=Bad.lynp')->{source}, "sub Bad() { \x{FFFD}\x{FFFD} }", 'bytes that are no text are shown as such');
};

subtest 'installing' => sub {
    my ($app, $dir) = fresh();
    my $file = 'components/Data/Box/component/Box.lynp';
    $BRANCH = $C2;    # (main has moved since the list was read)
    $GITHUB{$C2} = { $file => 'evil' };
    my $done = right($app, 'ui/remote/install', { repo => 'acme/ui', file => $file, commit => $C1 });
    is_deeply([ @$done{qw(path commit sha256)} ], [ 'ui/components/Box.lynp', $C1, sha256_hex(Encode::encode_utf8($BOX)) ], 'the commit that was looked at');
    is(slurp("$dir/ui/components/Box.lynp"), Encode::encode_utf8($BOX), 'as it was there');
    my $lock = JSON::PP->new->utf8->decode(slurp("$dir/lyn-ui.lock.json"));
    is_deeply([ @{ $lock->{components}{'ui/components/Box.lynp'} }{qw(repo branch commit file sourceSha256)} ], [ 'acme/ui', 'main', $C1, $file, $done->{sha256} ], 'written down');
    is_deeply($R->verify_lock("$dir/lyn-ui.lock.json"), {}, 'nothing has changed');
    is((grep { $_->{name} eq 'Box' } @{ right($app, "ui/remote?repo=acme/ui&branch=$C1")->{items} })[0]{installed}, $T, 'the list knows');
    refused($app, 'ui/remote/install', { repo => 'acme/ui', file => $file, commit => $C1 }, 400, qr/already exists/);
    right($app, 'ui/remote/install', { repo => 'acme/ui', file => $file, commit => $C1, force => $T });
    # The same commit with other bytes
    $GITHUB{$C1}{$file} .= "# changed\n";
    refused($app, 'ui/remote/install', { repo => 'acme/ui', file => $file, commit => $C1, force => $T }, 400, qr/doesn't match the sha256 in .*nothing was installed/);
    is(slurp("$dir/ui/components/Box.lynp"), Encode::encode_utf8($BOX), 'indeed');
    spew("$dir/ui/components/Box.lynp", $BOX . '# mine');
    is_deeply($R->verify_lock("$dir/lyn-ui.lock.json"), { 'ui/components/Box.lynp' => 'modified' }, 'a changed one is known');
    unlink "$dir/ui/components/Box.lynp";
    is_deeply($R->verify_lock("$dir/lyn-ui.lock.json"), { 'ui/components/Box.lynp' => 'missing' }, 'and a missing one');

    ($app, $dir) = fresh();
    is(right($app, 'ui/remote/install', { repo => 'acme/ui', file => 'components/form-parts/Field/component/Field.lyn-ui.json' })->{path}, 'ui/components/Field.lynp', 'a bundle');
    is(slurp("$dir/ui/components/Field.lynp"), Encode::encode_utf8("sub Field() { return <i>é</i>; }\n"), 'its source');
    $GITHUB{$C1}{'Needs.lynp'} = "sub Needs() { return <p><Unknown /></p>; }\n";
    $GITHUB{$C1}{'Bad.lynp'}   = "sub Bad() { return <p>; }\n";
    $GITHUB{$C1}{'None.lynp'}  = "sub helper() { return 1; }\n";
    $GITHUB{$C1}{'Big.lynp'}   = "sub Big() { return <p>" . ('x' x 210_000) . "</p>; }\n";
    refused($app, 'ui/remote/install', { repo => 'acme/ui', file => $_->[0] }, 400, $_->[1]) for [ 'Needs.lynp', qr/needs Unknown/ ], [ 'Bad.lynp', qr/does not compile/ ], [ 'None.lynp', qr/no Lyn components/ ], [ 'Big.lynp', qr/larger than/ ], [ 'components/Data/Box/docs/README.md', qr/Only \.lynp/ ], [ '../x.lynp', qr/Only \.lynp/ ];
    refused($app, 'ui/remote/install', {}, 400, qr/required/);
    refused($app, 'ui/remote/install', { file => 'Box.lynp', commit => $_ }, 422, qr/"commit"/) for 'main', 'abc', 'g' x 40, "$C1\n", ['x'];
    refused($app, 'ui/remote/install', { file => 'Box.lynp', force => 'yes' }, 422, qr/"force"/);
    is_deeply([ sort map { s{.*/}{}r } glob "$dir/ui/components/*" ], ['Field.lynp'], 'none of them was written');

    # Files in the way
    spew("$dir/lyn-ui.lock.json", 'junk');
    refused($app, 'ui/remote/install', { repo => 'acme/ui', file => 'loose/Chip.lynp' }, 400, qr/not a Lyn UI lock file/);
    is(slurp("$dir/lyn-ui.lock.json"), 'junk', 'a lock file that is not one is left as it is');
    unlink "$dir/lyn-ui.lock.json";
    symlink '/tmp/lyn-elsewhere.json', "$dir/lyn-ui.lock.json";
    refused($app, 'ui/remote/install', { repo => 'acme/ui', file => 'loose/Chip.lynp' }, 400, qr/symbolic link/);
    ok(!-e '/tmp/lyn-elsewhere.json', 'nothing is written through a link');
    unlink "$dir/lyn-ui.lock.json", "$dir/ui/components/Chip.lynp";
    symlink "$dir/target.lynp", "$dir/ui/components/Chip.lynp";
    refused($app, 'ui/remote/install', { repo => 'acme/ui', file => 'loose/Chip.lynp', force => $T }, 400, qr/symbolic link/);
    ok(!-e "$dir/target.lynp", 'also not the component');
};

subtest 'two installs at the same moment' => sub {
    my ($app, $dir) = fresh();
    $GITHUB{$C1}{"C$_.lynp"} = "sub C$_() { return <i>$_</i>; }\n" for 1 .. 6;
    my $start = Time::HiRes::time() + 0.3;
    my @pids;
    for my $n (1 .. 6, 1, 1) {
        my $pid = fork // die $!;
        if (!$pid) {
            Time::HiRes::sleep(0.001) while Time::HiRes::time() < $start;
            my ($status) = studio($app, 'ui/remote/install', { repo => 'acme/ui', file => "C$n.lynp", commit => $C1 });
            require POSIX;
            POSIX::_exit($status == 200 ? 0 : $status == 400 ? 1 : 2);
        }
        push @pids, $pid;
    }
    my %ended;
    for (@pids) { waitpid $_, 0; $ended{ $? >> 8 }++ }
    is_deeply(\%ended, { 0 => 6, 1 => 2 }, 'each file is written by one; the others hear that it exists');
    is_deeply([ sort keys %{ JSON::PP->new->utf8->decode(slurp("$dir/lyn-ui.lock.json"))->{components} } ], [ map { "ui/components/C$_.lynp" } 1 .. 6 ], 'and the lock file has all of them');
};

subtest 'a demo in Studio' => sub {
    plan skip_all => 'no sandbox here, so no demo is run' unless Lyn::Ui::RemoteDemo->kept_in_by;
    my ($app) = fresh();
    my $at = '/_lyn/studio/api/ui/remote/demo?repo=acme/ui&file=components/Data/Box/component/Box.lynp&demo=components/Data/Box/demo/Demo.lynp';
    my %frame = (headers => { 'Sec-Fetch-Site' => 'same-origin' });
    local $ENV{STUDIO_SECRET} = 'secret-of-the-app';
    my $res = ask($app, 'GET', $at, %frame);
    is($res->{status}, 200, 'is a page') or diag $res->{body};
    my $html = Encode::decode('UTF-8', $res->{body});
    like($html, qr{<b class="box">Ünï 😀 &lt;/script&gt; ✓</b>}, 'with the component in it');
    unlike($html, qr/<script[^>]+src=/, 'and all it needs: it asks no server for anything');
    like($res->{headers}{'content-security-policy'}, qr/\Asandbox allow-scripts;/, 'an origin of its own, in a tab too');
    is_deeply([ @{ $res->{headers} }{qw(cache-control x-frame-options referrer-policy x-content-type-options)} ], [qw(no-store SAMEORIGIN no-referrer nosniff)], 'and the other headers');
    for my $case ([ '/_lyn/studio/api/ui/remote/demo?repo=acme/ui&file=x.lynp', 400, qr/Both file and demo/ ], [ $at =~ s/Demo\.lynp/None.lynp/r, 500, qr/HTTP 404/ ], [ $at =~ s{demo=.*}{demo=loose/Chip.lynp}r, 500, qr/no component named Demo/ ]) {
        my $no = ask($app, 'GET', $case->[0], %frame);
        is($no->{status}, $case->[1], "refused with $case->[1]");
        like($no->{body}, $case->[2], 'that says why');
        like($no->{headers}{'content-security-policy'}, qr/\Asandbox/, 'with the same headers');
    }
    is(ask($app, 'GET', $at, headers => $_)->{status}, 403, 'only in a frame of Studio itself') for {}, { 'Sec-Fetch-Site' => 'cross-site' }, { 'Sec-Fetch-Site' => 'none' }, { 'Sec-Fetch-Site' => 'same-origin', 'X-Forwarded-For' => '1.2.3.4' };
};

subtest "somebody else's code" => sub {
    plan skip_all => 'no sandbox here, so no demo is run' unless Lyn::Ui::RemoteDemo->kept_in_by;
    my $demo = 'Lyn::Ui::RemoteDemo';
    my $x = "sub X() { return <b>x</b>; }\n";
    local $ENV{APP_KEY} = 'secret-of-the-app';
    my $page = sub ($code, %o) { my $html = eval { $demo->render($o{component} // $x, $code, title => 'T', %o) }; return defined $html ? $html : "ERROR $@" };
    my $server = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5) or die $!;
    my $port   = $server->sockport;
    my @before = glob File::Spec->tmpdir . '/lyn-demo-??????????';
    # What it can't do: each of these gives an error, or nothing
    my %tries = (
        'the environment'     => 'join(",", map { "$_=$ENV{$_}" } sort keys %ENV)',
        'a file'              => 'do { open(my $f, "<", "/etc/hosts") or die "no\n"; join "", <$f> }',
        'a file, from text'   => 'eval(q{open(my $f, "<", "/etc/hosts") or die "no\n"; join "", <$f>}) // die $@',
        'require of a file'   => 'require "/etc/hosts"', 'the network' => qq{IO::Socket::INET->new('127.0.0.1:$port') && 1}, 'do' => 'do "/etc/hosts" or die "no\n"',
        '@INC'                => 'do { @INC = ("/tmp"); require Foo; 1 }',
        'a program'           => 'system("id") == 0 ? 1 : die("no\n")', 'a shell' => '`id` || die("no\n")', 'fork' => 'fork() // die("no\n")', 'kill' => 'kill(0, getppid()) || die("no\n")',
        'Lyn::Env'            => 'keys(%{ Lyn::Env->load("/etc/hosts") }) || die("no\n")', 'POSIX' => 'POSIX::open("/etc/hosts", 0)', 'the compiler' => 'Lyn::Compiler::FileCompiler->compile_file("/etc/hosts")',
        'a config'            => 'Lyn::Config->load("/etc") && die("no\n")', 'DynaLoader' => 'DynaLoader::dl_load_file("/usr/lib/libSystem.dylib", 0) // die("no\n")', 'the runtime files' => 'Lyn::Runtime::BrowserRuntime::_slurp("/etc/hosts")',
        'a database'          => 'Db->connection && 1', 'the queue' => 'Lyn::Queue->dispatch("x", {})', 'the operators themselves' => 'Opcode::opmask() && 1', 'B' => 'B::main_cv() && 1',
    );
    for my $what (sort keys %tries) {
        my $html = $page->("sub Demo() { my \$r = eval { $tries{$what} }; return <b>{defined(\$r) && length(\$r) ? 'GOT ' . \$r : 'NOTHING'}</b>; }\n");
        ok($html =~ /\AERROR The demo doesn't work: / || $html =~ /<b>NOTHING<\/b>/ || $html !~ /secret-of-the-app|localhost|uid=|<b>GOT 1<\/b>/, "no way to $what") or diag substr($html, 0, 600);
        unlike($html, qr/secret-of-the-app|127\.0\.0\.1\s|uid=\d|GOT 1</, 'nothing of this computer') or diag $what;
    }
    unlike($page->("BEGIN { `touch /tmp/lyn-demo-begin-$$` }\nsub Demo() { return <b>x</b>; }\n"), qr/<b>x/, 'nor while it is compiled');
    ok(!-e "/tmp/lyn-demo-begin-$$", 'indeed');
    # What it can
    like($page->("use List::Util qw(max);\nuse POSIX qw(floor);\nsub Demo() { return <b>{max(1, floor(4.9))} {sprintf('%.2f', 2.5)} <X /></b>; }\n"), qr{<b>4 2\.50 <b>x</b></b>}, 'reckon, and show');
    like($page->("sub Demo() { print 'HELLO'; return <b>x</b>; }\n"), qr/\A<!DOCTYPE html>/i, 'what it prints is not in the page');
    # What goes wrong is said
    like($page->("sub Demo() { die \"ouch\\n\"; }\n"), qr/\AERROR The demo doesn't work: ouch\n\z/, 'an error');
    like($page->("sub Demo() { my \$x = ; return <b>x</b>; }\n"), qr/\AERROR The demo doesn't work: demo\.lynp/, 'where it does not compile');
    like($page->("sub Other() { return <b>x</b>; }\n"), qr/no component named Demo/, 'without a Demo');
    # And it ends
    my $t = Time::HiRes::time();
    like($page->("sub Demo() { my \$i = 0; while (1) { \$i++ } return <b>x</b>; }\n", seconds => 1), qr/was stopped: it took longer than 1 seconds/, 'one that never ends');
    cmp_ok(Time::HiRes::time() - $t, '<', 8, 'soon');
    like($page->("sub Demo() { warn('x' x 1000) for 1 .. 100000; return <b>x</b>; }\n", max_bytes => 100_000), qr/was stopped: it printed more than 100000 bytes/, 'one that prints without end');
    like($page->("sub Demo() { return <b>{'x' x 200000}</b>; }\n", max_bytes => 100_000), qr/was stopped: it printed more than 100000 bytes/, 'a page that is too large');
    like($page->("sub Demo() { my \@a; push \@a, 'x' x 10_000_000 for 1 .. 5000; return <b>x</b>; }\n", memory_mb => 300), qr/\AERROR/, 'one that wants all the memory');
    is_deeply([ glob File::Spec->tmpdir . '/lyn-demo-??????????' ], \@before, 'and nothing of them stays behind');

    # The same demo again while it runs: they take turns, and one that waits too long says so
    my $lock = Lyn::Ui::RemoteDemo::_lock(sha256_hex(Encode::encode_utf8("$x\0sub Demo() { return <b>x</b>; }\n")), 1);
    like($page->("sub Demo() { return <b>x</b>; }\n", seconds => 0.3), qr/still running\. Try again/, 'one run at a time');
    close $lock;
    like($page->("sub Demo() { return <b>x</b>; }\n"), qr/<b>x<\/b>/, 'and then the next');
};

subtest 'what the system keeps in, without what Perl refuses' => sub {
    my $by = Lyn::Ui::RemoteDemo->kept_in_by or plan skip_all => 'no sandbox here, so no demo is run';
    my $dir = abs_path(tempdir(CLEANUP => 1)) . '/a "folder" ü';
    mkdir $dir or die $!;
    symlink abs_path("$RealBin/../lib"), "$dir/lib" or die $!;
    spew("$dir/mine", 'mine');
    my $other = app_dir('secret' => 'of somebody');
    my $run = sub ($code, %limit) {
        my $lock = $by eq 'filter' ? 'BEGIN { Lyn::Ui::DemoFilter->apply }' : '';
        my $said = eval {
            Lyn::Ui::RemoteDemo::_run($dir, { seconds => $Lyn::Ui::RemoteDemo::SECONDS, bytes => 100_000, memory_mb => 512, %limit }, '-MLyn::Ui::DemoFilter', '-MIO::Socket::INET', '-MPOSIX', '-MSocket', '-MDynaLoader',
                '-e', "$lock no warnings; \$| = 1; print eval { $code } // 'no'", $dir, $other);
        };
        return $said // "ERROR $@";
    };
    my $server = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5) or die $!;
    my $port   = $server->sockport;
    is($run->('1 + 1'), '2', 'it runs');
    is($run->('join ",", grep { !/\A(?:LANG|LC_ALL|TZ|(?:DY)?LD_LIBRARY_PATH|__CF_USER_TEXT_ENCODING|SHLVL|PWD|OLDPWD|_)\z/ } sort keys %ENV'), 'HOME,PATH,TMPDIR', 'with an environment of its own');
    is($run->('open my $f, "<", "$ARGV[0]/mine" or die; <$f>'), $by eq 'sandbox' ? 'mine' : 'no', "macOS lets it read its own folder; Linux's filter, no file at all");
    for my $case (
        [ 'connect to this computer', "IO::Socket::INET->new('127.0.0.1:$port') ? 'yes' : undef" ],
        [ 'listen',                   "IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1) ? 'yes' : undef" ],
        [ 'send a packet',            "socket(my \$s, AF_INET, SOCK_DGRAM, 0) && send(\$s, 'x', 0, pack_sockaddr_in($port, inet_aton('127.0.0.1'))) ? 'yes' : undef" ],
        [ 'a socket of the system',   'socket(my $s, AF_UNIX, SOCK_STREAM, 0) && connect($s, pack_sockaddr_un("/var/run/syslog")) ? "yes" : undef' ],
        [ 'read a file of somebody',  'my $f; open($f, "<", "$ARGV[1]/secret") ? <$f> : undef' ],
        [ 'read it another way',      'my $fd = POSIX::open("$ARGV[1]/secret", POSIX::O_RDONLY()); defined $fd ? "yes" : undef' ],
        [ 'list a folder',            'opendir(my $d, $ARGV[1]) ? join(",", readdir $d) : undef' ],
        [ 'whether a file is there',  '-e "$ARGV[1]/secret" ? "yes" : undef' ],
        [ 'read a setting of the system', 'my $f; open($f, "<", "/etc/hosts") ? <$f> : undef' ],
        [ 'read the environment of the server', 'my $f; open($f, "<", "/proc/" . getppid() . "/environ") ? "yes" : undef' ],
        [ 'write a file',             'open(my $f, ">", "$ARGV[0]/new") ? "yes" : undef' ],
        [ 'empty one',                'open(my $f, ">", "$ARGV[0]/mine") ? "yes" : undef' ],
        [ 'delete one',               'unlink("$ARGV[0]/mine") ? "yes" : undef' ],
        [ 'rename one',               'rename("$ARGV[0]/mine", "$ARGV[0]/yours") ? "yes" : undef' ],
        [ 'make a folder, a link or a pipe', 'mkdir("$ARGV[0]/d") || symlink("/etc", "$ARGV[0]/l") || POSIX::mkfifo("$ARGV[0]/p", 0600) ? "yes" : undef' ],
        [ 'start a program in its place', 'exec { "/bin/echo" } "echo", "yes"; undef' ],
        [ 'start a program',          'system("/bin/echo", "yes") == 0 ? "yes" : undef' ],
        [ 'a process of its own',     'my $p = fork; defined $p ? ($p ? "yes" : "") : undef' ],
        [ 'signal the server',        'kill(0, getppid()) ? "yes" : undef' ],
    ) {
        is($run->($case->[1]), 'no', "no way to $case->[0]");
    }
    is(slurp("$dir/mine"), 'mine', 'its folder is as it was');
    is_deeply([ sort map { s{.*/}{}r } glob "\Q$dir\E/*" ], [ 'lib', 'mine' ], 'indeed');

    # Limits
    my $t = Time::HiRes::time();
    like($run->('close STDOUT; close STDERR; sleep 60', seconds => 1), qr/was stopped: it took longer than 1 seconds/, 'one that says it has ended and goes on');
    like($run->('sleep 60', seconds => 1), qr/was stopped: it took longer than 1 seconds/, 'one that sleeps');
    cmp_ok(Time::HiRes::time() - $t, '<', 20, 'soon');
    like($run->('print "x" x 65536 while 1', bytes => 1_000_000), qr/was stopped: it printed more than 1000000 bytes/, 'one that prints without end');
    like($run->('kill KILL => $$; sleep 1; "yes"'), $by eq 'sandbox' ? qr/its process ended with status 9/ : qr/\A(?:yes|no)\z/, 'one that ends itself');
    like($run->('print STDERR "b\xc3\xa9 $ARGV[0]/x"; POSIX::_exit(3)'), qr/\AERROR The demo doesn't work: bé x\n\z/, 'what it says when it fails, without the folder');
};

subtest 'where nothing keeps a demo in' => sub {
    my $demo = 'Lyn::Ui::RemoteDemo';
    is($demo->kept_in_by('darwin'), $^O eq 'darwin' ? 'sandbox' : undef, 'macOS: its sandbox') if $^O eq 'darwin' || !-e '/usr/bin/sandbox-exec';
    is($demo->kept_in_by($_), undef, "$_: nothing") for 'freebsd', 'MSWin32', 'openbsd';
    { local $Lyn::Ui::RemoteDemo::SANDBOX = '/none'; is($demo->kept_in_by('darwin'), undef, 'macOS without it'); is_deeply([ Lyn::Ui::RemoteDemo::_mac_sandbox($^X, '/tmp') ], []); }
    local $^O = 'freebsd';
    ok(!eval { $demo->render("sub X() { return <b>x</b>; }\n", "sub Demo() { return <b>x</b>; }\n"); 1 }, 'a demo isn\'t run');
    like($@, qr/\ADemos aren't run on this system: only on macOS, and on Linux .* Its source is in the Code tab\.\n\z/, 'and Studio says why');
    my ($app) = fresh();
    my $res = ask($app, 'GET', '/_lyn/studio/api/ui/remote/demo?repo=acme/ui&file=components/Data/Box/component/Box.lynp&demo=components/Data/Box/demo/Demo.lynp', headers => { 'Sec-Fetch-Site' => 'same-origin' });
    is($res->{status}, 500);
    like($res->{body}, qr/\ADemos aren't run on this system/, 'in the frame');
};

subtest "Linux's filter, as the kernel reads it" => sub {
    my $filter = 'Lyn::Ui::DemoFilter';
    ok(!$filter->is_known('riscv64'), 'not for every processor');
    ok(!eval { $filter->apply('riscv64'); 1 }, 'it can\'t be put on there'), is($@, "There is no filter for riscv64 processors\n");
    my ($allow, $refuse, $kill) = (0x7FFF0000, 0x00050001, 0x80000000);
    my $asks = sub ($machine, $number, $second = 0, $arch = undef) {
        my @ops = $filter->program($machine);
        my %word = (0 => $number, 4 => $arch // { x86_64 => 0xC000003E, aarch64 => 0xC00000B7 }->{$machine}, 24 => $second);
        my ($at, $a) = (0, undef);
        while (1) {
            my ($code, $yes, $no, $value) = @{ $ops[$at++] // return 'past the end' };
            if    ($code == 0x20) { $a = $word{$value} // return "reads $value" }
            elsif ($code == 0x06) { return $value }
            else                  { $at += ($code == 0x15 ? $a == $value : $a >= $value) ? $yes : $no }
        }
    };
    for my $case ([ x86_64 => 0, 1, 2, 257, 41, 42, 56, 57, 59, 62, 72, 16, 157, 101, 435 ], [ aarch64 => 63, 64, undef, 56, 198, 203, 220, undef, 221, 129, 25, 29, 167, 117, 435 ]) {
        my ($machine, $read, $write, $open, $openat, $socket, $connect, $clone, $fork, $exec, $signal, $fcntl, $ioctl, $prctl, $ptrace, $clone3) = @$case;
        is($asks->($machine, $_), $allow, "$machine: call $_ goes on") for $read, $write;
        is($asks->($machine, $_), $refuse, "$machine: call $_ is refused") for grep { defined } $open, $openat, $socket, $connect, $clone, $fork, $exec, $signal, $prctl, $ptrace, $clone3, 9999;
        is($asks->($machine, $fcntl, $_), $allow, "fcntl $_") for 0 .. 4, 1030;
        is($asks->($machine, $fcntl, $_), $refuse, "no fcntl $_ (it makes the kernel send signals)") for 8, 10, 15, 1024;
        is($asks->($machine, $ioctl, 0x5401), $allow, 'whether it is a terminal'), is($asks->($machine, $ioctl, 0x5412), $refuse, 'but nothing typed into one');
        is($asks->($machine, $read, 0, 0x40000003), $kill, 'a call of another processor\'s kind');
        ok(!grep({ $_->[1] > 255 || $_->[2] > 255 } $filter->program($machine)), 'no jump is too far for the kernel');
    }
    is($asks->('x86_64', 0x40000000), $refuse, 'x32');
};

subtest "the demo's process, from inside" => sub {
    # (it gives up its files and operators for good: what can be looked at without that)
    my $dir = app_dir('demo.json' => JSON::PP->new->encode({ title => 'T', component => $BOX, demo => $DEMO }));
    my $locked = 0;
    my $html = Lyn::Ui::DemoProcess::document($dir, sub { $locked++; return [] });
    ok(!eval { Lyn::Ui::DemoProcess::lock_down(''); 1 }, 'nothing is run where nothing keeps it in'), like($@, qr/Nothing keeps/);
    is($locked, 1, 'it is locked down once, before any of the code runs');
    like($html, qr/<b class="box">Ünï 😀 &lt;\/script&gt; ✓<\/b>/, 'and gives the page');
    my %opens = map { $_ => 1 } qw(open);
    ok(Lyn::Ui::DemoProcess::may_call(@$_, \%opens), "may call $_->[0]::$_->[1]") for [ 'List::Util', 'max' ], [ 'POSIX', 'floor' ], [ 'Lyn::Runtime::Helpers', 'esc_html' ], [ 'B', 'svref_2object' ];
    ok(!Lyn::Ui::DemoProcess::may_call(@$_, \%opens), "not $_->[0]::$_->[1]") for [ 'POSIX', 'open' ], [ 'B', 'main_cv' ], [ 'Lyn::Env', 'load' ], [ 'Lyn::Db', 'connect' ], [ 'Lyn::Ui::RemoteRegistry', 'install' ];
    my %found = map { ("$_->[0]::$_->[1]" => 1) } Lyn::Ui::DemoProcess::functions();
    ok($found{$_}, "it looks at $_") for 'Lyn::Env::load', 'Lyn::Project::new', 'JSON::PP::new';
    my %allowed = map { $_ => 1 } Lyn::Ui::DemoProcess::allowed_ops();
    ok($allowed{'!select'}, 'and takes away what a group of operators has too much');
    ok(!eval { Lyn::Ui::DemoProcess::document(app_dir(), sub { }) ; 1 }, 'without a demo.json'), like($@, qr/demo\.json/, 'it says so');
};

done_testing;
