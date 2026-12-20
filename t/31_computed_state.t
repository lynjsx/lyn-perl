use v5.34;
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use FindBin;
use JSON::PP ();

use Lyn::Compiler::FileCompiler;
use Lyn::Http::App;
use Lyn::Http::Request;

# A state() variable that the component's body assigns is computed: the same code with a plain variable
# (docs/components.md, "Reactive State & Derived Values"). An event handler can't change it too.

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'computed-test-secret-0123456789abcdef';

my ($NODE) = grep { -x $_ } map { "$_/node" } split /:/, $ENV{PATH} // '';
my $JSON = JSON::PP->new->utf8->canonical->allow_nonref;
our $ADMIN = 0;
{ package T; sub admin { return $main::ADMIN } }

sub write_file ($path, $content) {
    make_path(dirname($path));
    open my $fh, '>:encoding(UTF-8)', $path or die "$path: $!";
    print $fh $content;
    close $fh;
}

sub page_of ($src) {
    my $dir = tempdir(CLEANUP => 1);
    write_file("$dir/ui/pages/index.lynp", $src);
    my $res = Lyn::Http::App->new(root => $dir, dev => 0)->handle(Lyn::Http::Request->new(path => '/'));
    return $res->body;
}

sub compiled ($src) { return Lyn::Compiler::FileCompiler->compile_source($src, file => 'page.lynp') }
sub compile_error ($src) { local $@; return eval { compiled($src); 1 } ? '' : "$@" }

# The text of #out at first and after each click on #inc, in the fake browser (t/js/fake-browser.cjs)
sub clicked ($body, $clicks) {
    my $dir = tempdir(CLEANUP => 1);
    write_file("$dir/run.cjs", 'const IN = ' . JSON::PP->new->allow_nonref->encode({
        lib => "$FindBin::Bin/js/fake-browser.cjs", dist => "$FindBin::Bin/../runtime/dist", clicks => $clicks,
        page => { status => 200, headers => { 'Content-Type' => 'text/html; charset=utf-8' }, body => $body },
    }) . ";\n" . <<'JS');
const { installBrowser, settle } = require(IN.lib);
const errors = [];
console.error = (...a) => errors.push(a.map(String).join(' '));
(async () => {
  const b = installBrowser({ '/': IN.page }, '/');
  const seen = [b.$('#out').textContent];
  b.start(IN.dist);
  for (let i = 0; i < IN.clicks; i++) { b.$('#inc').click(); await settle(); seen.push(b.$('#out').textContent); }
  require('fs').writeSync(1, JSON.stringify(errors.length ? errors : seen));
  process.exit(0);
})();
JS
    open my $out, '-|', $NODE, "$dir/run.cjs" or die "node: $!";
    return $JSON->decode(do { local $/; <$out> });
}

sub component ($body, $name = 'X') {
    return "sub $name() {\n    my \$count = state(0);\n$body\n"
        . "    return <main><button id=\"inc\" onClick={sub { \$count++; }}>{\$count}</button><p id=\"out\">{\$level}</p></main>;\n}\n";
}

# name => [the body, the same with a plain variable, #out at first and after each of 3 clicks]
my @FORMS = (
    [ 'if/else', 'my $level = state("low"); if ($count > 2) { $level = "high"; } else { $level = "low"; }',
        'my $level = "low"; if ($count > 2) { $level = "high"; } else { $level = "low"; }', [qw(low low low high)] ],
    [ 'postfix if', 'my $level = state("low"); $level = "high" if $count > 1;', 'my $level = "low"; $level = "high" if $count > 1;', [qw(low low high high)] ],
    [ 'a chain', 'my $big = state(0); my $level = state("low"); $big = $count > 1; $level = "high" if $big;',
        'my $big = 0; my $level = "low"; $big = $count > 1; $level = "high" if $big;', [qw(low low high high)] ],
    [ 'a first value on two lines', "my \$level = state(\n  'low' # at first\n);\n\$level = 'high' if \$count > 1;",
        "my \$level = \n  'low' # at first\n;\n\$level = 'high' if \$count > 1;", [qw(low low high high)] ],
    [ 'no first value', 'my $level = state(); $level = "high" if $count > 1;', 'my $level = undef; $level = "high" if $count > 1;', [ '', '', 'high', 'high' ] ],
    [ 'list assignment', 'my $level = state(1); ($level, my $b) = ($count, 2);', 'my $level = 1; ($level, my $b) = ($count, 2);', [qw(0 1 2 3)] ],
    [ 'no state read', 'my $level = state("user"); $level = "admin" if "a" eq "a";', 'my $level = "user"; $level = "admin" if "a" eq "a";', [qw(admin admin admin admin)] ],
    [ 'after a double-quoted text', 'my $level = state("low"); if ($count > 1) { my $t = uc("it\'s"); $level = "$t high"; }',
        'my $level = "low"; if ($count > 1) { my $t = uc("it\'s"); $level = "$t high"; }', [ 'low', 'low', "IT'S high", "IT'S high" ] ],
    [ 'a loop without state', 'my $level = state(0); for my $n (1, 2) { $level += $n; }', 'my $level = 0; for my $n (1, 2) { $level += $n; }', [qw(3 3 3 3)] ],
);
for my $form (@FORMS) {
    my ($name, $code, $plain, $expected) = @$form;
    my ($x, $y) = map { compiled(component($_)) } $code, $plain;
    is($x->{js_components}{X}, $y->{js_components}{X}, "$name: the browser code of a plain variable");
    s/F_[0-9a-f]{12}/F/g for $x->{perl_code}, $y->{perl_code}; # (the package is named after the source)
    is($x->{perl_code}, $y->{perl_code}, "$name: the server code of a plain variable");
    my $body = page_of(component($code, 'Index'));
    like($body, qr/<p[^>]*>(?:<!--.*?-->)?\Q$expected->[0]\E/, "$name: what the server renders");
    unlike($body, qr/"state":\{[^{}]*"level"/, "$name: it is not in the page's state");
    SKIP: { skip 'node is not installed', 1 unless $NODE; is_deeply(clicked($body, 3), $expected, "$name: what the browser shows"); }
}

is(compiled("sub X() { my \$n = state('a'); \$n = 'b'; return <p>{\$n}</p>; }")->{js_components}{X}, '', 'nothing reactive is left: no JavaScript');

subtest 'the documented example' => sub {
    open my $fh, '<:encoding(UTF-8)', "$FindBin::Bin/../docs/components.md" or die $!;
    my ($doc) = do { local $/; <$fh> } =~ /^```perl\n(sub Stock\b.*?)^```/ms or return fail('it is there');
    $doc =~ s/<button /<button id="inc" /;
    $doc =~ s/(return )(.*?);\n/$1<div id="out">$2<\/div>;\n/;
    SKIP: {
        skip 'node is not installed', 1 unless $NODE;
        is_deeply(clicked(page_of("${doc}sub Index() { return <Stock />; }\n"), 3), [ '0: low', '1: low', '2: low', '3: high' ], 'it works');
    }
};

# What a handler does with a variable the body computes
for my $change ('$level = 3', '$level++', '--$level', '$level .= "x"', '$level->{a} = 1', 'push @$level, 1', '($level, $count) = (1, 2)', 'if ($count) { $level = 1; }') {
    like(compile_error("sub X() {\n  my \$count = state(0);\n  my \$level = state([]);\n  \$level = [\$count];\n  return <p onClick={sub { $change; }}>{\$level}</p>;\n}\n"),
        qr/\Apage\.lynp:5:\d+: .*state variable "\$level" is computed in the component body and also changed in an event handler\. Change it in one place: compute it in the body, or let handlers change it and compute a second variable from it/,
        "a handler with $change is an error");
}
like(compile_error("sub X() {\n  my \$n = state(0);\n  my \$v = state(1);\n  \$v = \$n;\n  my \$reset = sub { \$v = 0; };\n  return <p onClick={\$reset}>{\$v}</p>;\n}\n"),
    qr/\Apage\.lynp:5:\d+: .*"\$v" is computed/, 'a handler kept in a variable');
for my $code ('my $v = 1; $v++; $n = $v;', 'for my $v (1, 2) { $n += $v; }') {
    is(compile_error("sub X() {\n  my \$n = state(0);\n  my \$v = state(1);\n  \$v = \$n;\n  return <p onClick={sub { $code }}>{\$v}</p>;\n}\n"), '', "a variable of the handler's own: $code");
}

# context(), live() and call() variables still change in event handlers only
for my $declared ([ context => "my \$v = context('v', 0);" ], [ live => "my \$v = live('ch', []);" ], [ call => "my (\$v, \$status) = call('/x');" ]) {
    for my $assign ('$v = $n;', '$v = 1 if $n;', 'for my $i (1, 2) { $v = $i; }') {
        like(compile_error("sub X() {\n  my \$n = state(0);\n  $declared->[1]\n  $assign\n  return <p onClick={sub { \$n++; }}>{\$v}</p>;\n}\n"),
            qr/\Apage\.lynp:4:\d+: \$v is $declared->[0]\(\.\.\.\), which only event handlers change/, "$declared->[0]() and $assign");
    }
}

# What isn't an assignment of the body leaves state as it was
for my $code ('push @{$v}, 2;', '$v->[0] = 2;', 'for my $v (1, 2) { my $w = $v; }', 'if ($n) { my $v = 1; }', 'my $set = sub { $v = [1]; };') {
    like(compiled("sub X() { my \$n = state(0); my \$v = state([1]); $code return <p onClick={sub { \$v = [\$n]; }}>{\$v}</p>; }")->{js_components}{X},
        qr/texts: \{ "1": \(s, p\) => \(s\.v\) \}/, "still state: $code");
}

subtest 'data of a branch the server rules out stays on the server' => sub {
    my $src = <<'LYNP';
sub Index() {
    my $count = state(0);
    my $secret = join('-', 's3cr3t', 'v4lue');
    my $label = state('no');
    if (T::admin()) { $label = $secret if $count > 0; }
    return <main><button id="inc" onClick={sub { $count++; }}>{$count}</button><p id="out">{$label}</p></main>;
}
LYNP
    my $guest = page_of($src);
    unlike($guest, qr/s3cr3t-v4lue/, "a guest's page");
    local $ADMIN = 1;
    my $admin = page_of($src);
    SKIP: {
        skip 'node is not installed', 2 unless $NODE;
        is_deeply(clicked($guest, 1), [qw(no no)], 'a guest');
        is_deeply(clicked($admin, 1), [qw(no s3cr3t-v4lue)], 'an admin');
    }
};

done_testing;
