use v5.34;
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
binmode(Test::More->builder->$_, q(:encoding(UTF-8))) for qw(output failure_output todo_output);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use FindBin;
use Encode qw(encode_utf8 decode_utf8);
use JSON::PP ();

use Lyn::Compiler::FileCompiler;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Runtime::BrowserRuntime;
use Lyn::Auth;
use Lyn::Config;
use Lyn::Project;

# The findings of the docs-only challenge (feedback/doc-challenge-2026-12-17.md), one subtest each (DC-xx): what an
# app built from the docs alone ran into. The browser parts run in Node, against runtime/dist and a small DOM (t/js).

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'doc-challenge-test-secret-0123456789abcdef';

my ($NODE) = grep { -x $_ } map { "$_/node" } split /:/, $ENV{PATH} // '';
my $ROOT = "$FindBin::Bin/..";
my $DIST = "$ROOT/runtime/dist";
my $JSON = JSON::PP->new->utf8->canonical->allow_nonref;
my $JS = JSON::PP->new->ascii->canonical->allow_nonref;    # (JSON in JS source: node_eval writes characters)

sub write_file ($path, $content) {
    make_path(dirname($path));
    open my $fh, '>:encoding(UTF-8)', $path or die "$path: $!";
    print $fh $content;
    close $fh;
}

# An app directory with these files ({ 'ui/pages/x.lynp' => '...' })
sub app_dir ($files) {
    my $dir = tempdir(CLEANUP => 1);
    write_file("$dir/$_", $files->{$_}) for keys %$files;
    return $dir;
}

sub request ($app, %args) {
    return $app->handle(Lyn::Http::Request->new(%args));
}

# The compile error of a .lynp source ('' when it compiles)
sub compile_error ($src, $file = 'page.lynp') {
    local $@;
    return eval { Lyn::Compiler::FileCompiler->compile_source($src, file => $file); 1 } ? '' : "$@";
}

sub compiled ($src, $file = 'page.lynp') {
    return Lyn::Compiler::FileCompiler->compile_source($src, file => $file);
}

# Runs JS in Node: the runtime (runtime/dist/lyn.js) and the Perl functions (runtime/perl.js) as __pe.php / __pe.pl.
# The script's last expression, as JSON, is the answer.
sub node_eval ($js) {
    my $dir = tempdir(CLEANUP => 1);
    open my $fh, '>:encoding(UTF-8)', "$dir/run.cjs" or die $!;
    print $fh <<"JS", "const __out = (() => { $js })();\nprocess.stdout.write(JSON.stringify(__out));\n";
const fs = require('fs'), vm = require('vm');
const sb = { console };
sb.window = sb; sb.globalThis = sb;
vm.createContext(sb);
vm.runInContext(fs.readFileSync('$DIST/lyn.js', 'utf8'), sb);
vm.runInContext('__pe.pl = (' + fs.readFileSync('$ROOT/runtime/perl.js', 'utf8').replace(/^\\/\\*[\\s\\S]*?\\*\\/\\s*/, '').trim().replace(/;\$/, '') + ')({ php: __pe.php, global: globalThis })', sb);
const pl = vm.runInContext('__pe.pl', sb), php = vm.runInContext('__pe.php', sb);
const inCtx = (code) => vm.runInContext(code, sb);
JS
    close $fh;
    open my $out, '-|', $NODE, "$dir/run.cjs" or die "node: $!";
    my $got = do { local $/; <$out> } // '';
    close $out;
    return eval { $JSON->decode($got) } // { error => $got };
}

# The pages of an app with these files, as { path => { status, headers, body } }, for browser()
sub pages_of ($files, @paths) {
    my $dir = app_dir({ map { ("ui/pages/$_.lynp" => $files->{$_}) } keys %$files });
    my $app = Lyn::Http::App->new(root => $dir, dev => 0);
    my %pages;
    for my $path (@paths) {
        my $res = request($app, path => $path);
        is($res->status, 200, "$path renders") or diag($res->body);
        $pages{$path} = { status => 200, headers => { 'Content-Type' => 'text/html; charset=utf-8' }, body => $res->body };
    }
    return \%pages;
}

# Runs a scenario in the fake browser (t/js/fake-browser.cjs), as t/24 does
sub browser ($name, $pages, $start, $scenario) {
    SKIP: {
        skip 'node is not installed', 1 unless $NODE;
        my $dir = tempdir(CLEANUP => 1);
        my %in = (lib => "$FindBin::Bin/js/fake-browser.cjs", dist => $DIST, start => $start, pages => $pages);
        open my $fh, '>:raw', "$dir/scenario.cjs" or die $!;
        print $fh 'const IN = ', $JSON->encode(\%in), ";\n", <<'JS', "(async () => {\n", $scenario, <<'JS';
const assert = require('assert');
const { installBrowser, settle } = require(IN.lib);
const pages = IN.pages;
const reported = [];
console.error = (...a) => reported.push(a.map(String).join(' '));
let b, $, $$, errors;
function open_() { b = installBrowser(pages, IN.start); ({ $, $$, errors } = b); }
function start() { b.start(IN.dist); }
open_();
JS
})().then(() => { require('fs').writeSync(1, 'ok'); process.exit(0); }, (e) => { require('fs').writeSync(1, String((e && e.stack) || e)); process.exit(1); });
JS
        close $fh;
        open my $out, '-|', $NODE, "$dir/scenario.cjs" or die "node: $!";
        my $got = do { local $/; <$out> } // '';
        close $out;
        is($got, 'ok', $name);
    }
}

# A finding's subtest. One that dies (as on the code before the fix, where a method isn't there yet) fails, and the
# next one still runs.
sub finding ($name, $code) {
    subtest $name => sub {
        return if eval { $code->(); 1 };
        my $err = $@;
        die $err if ref($err) && ref($err) =~ /Test::Builder::Exception/;    # (plan skip_all)
        fail("died: $err");
    };
}

# ---------------------------------------------------------------------------------------------------------------
# The browser compiler: Perl it can't translate is a compile error at the file and line; what it translates runs as
# Perl does
# ---------------------------------------------------------------------------------------------------------------

finding 'DC-01: unsupported Perl in browser code is a compile error with its file and line' => sub {
    my $err = compile_error(<<'LYNP', 'ui/pages/x.lynp');
sub X() {
    my $n = state(0);
    return (
        <button onClick={sub {
            local $n = 1;
        }}>{$n}</button>
    );
}
LYNP
    like($err, qr{\Aui/pages/x\.lynp:4:\d+: .*in browser code, this declaration is not supported: local}, 'local: file, line and why');

    like(compile_error("sub X() { my \$n = state(0); return <b onClick={sub { \$n = wantarray(); }}>{\$n}</b>; }\n"),
        qr/wantarray\(\.\.\.\) is not supported/, 'a builtin the browser has not');
    like(compile_error("sub X() { my \$n = state(0); return <b onClick={sub { \$n = \$n << 2; }}>{\$n}</b>; }\n"),
        qr/in browser code/, 'an operator it has no form for');
    like(compile_error("sub X() { my \$n = state(''); return <b onClick={sub { \$n = 'x' if \$n =~ /\$n/; }}>{\$n}</b>; }\n"),
        qr/a variable in a regex/, 'a regex built from a variable');

    # What it does translate: loops, statement modifiers, list assignment, swaps, next/last, regexes and captures
    my $c = compiled(<<'LYNP');
sub X() {
    my $out = state('');
    my $a = state(1);
    my $b = state(2);
    return (
        <button onClick={sub {
            my @seen;
            for my $i (1 .. 5) { next if $i == 2; last if $i > 4; push @seen, $i; }
            my %h = (one => 1, two => 2);
            my $total = 0;
            $total += $h{$_} for sort keys %h;
            my ($x, $y) = ($a, $b);
            ($a, $b) = ($b, $a);
            my $i = 0;
            while ($i < 3) { $i++; }
            my $s = 'abc123';
            my $digits = $s =~ /(\d+)$/ ? $1 : 'none';
            (my $t = $s) =~ s/\d/#/g;
            $out = join(',', @seen) . "|$total|$x$y|$a$b|$i|$digits|$t|" . scalar(@seen) . "|$#seen";
        }}>{$out}</button>
    );
}
LYNP
    my $js = $c->{js_components}{X};
    SKIP: {
        skip 'node is not installed', 3 unless $NODE;
        my $r = node_eval(<<"JS");
const defs = {};
inCtx('globalThis.__lyn = Object.assign(globalThis.__lyn || {}, { register: (n, d) => { globalThis.__def = d; } });');
inCtx(${\ $JS->encode($js) });
const d = inCtx('__def');
const s = { out: '', a: 1, b: 2 };
d.events[0].fn(s, {}, {});
return s;
JS
        is($r->{out}, '1,3,4|3|12|21|3|123|abc###|3|2', 'the handler runs as the Perl does') or diag explain $r;
        is_deeply([ @$r{qw(a b)} ], [ 2, 1 ], 'tuple swap');
        unlike($js, qr/\blet \$_\b|\$_ =/, 'no generated name collides');
    }
};

finding 'DC-02: a server function in map/grep in a handler is a compile error' => sub {
    my $err = compile_error(<<'LYNP');
sub triple($x) { return $x * 3; }
sub X() {
    my $v = state([]);
    return <button onClick={sub { $v = [ map { triple($_) } 1 .. 3 ]; }}>{scalar(@$v)}</button>;
}
LYNP
    like($err, qr/page\.lynp:4:.*triple\(\) is a server function: it can't be called in a map/, 'with the way out');
    is(compile_error(<<'LYNP'), '', 'a for loop calls it');
sub triple($x) { return $x * 3; }
sub X() {
    my $v = state([]);
    return <button onClick={sub { my @out; for my $i (1 .. 3) { push @out, triple($i); } $v = [@out]; }}>{scalar(@$v)}</button>;
}
LYNP
};

finding 'DC-03: Page->title with a local does not make a page an island, and Page->query stays on the server' => sub {
    my $dir = app_dir({
        'ui/pages/index.lynp'  => "sub Index() { return <p>home</p>; }\n",
        'ui/pages/search.lynp' => <<'LYNP',
sub Counter2() {
    my $n = state(0);
    return <p id="c2"><button onClick={sub { $n++; }}>+1</button> <b>{$n}</b></p>;
}
sub Search() {
    my $q = Page->query('q') // '';
    Page->title("Search: $q");
    return <section id="srch"><h1>Results for {$q}</h1><Counter2 /></section>;
}
LYNP
        'ui/pages/titled.lynp' => "sub Titled() { my \$n = 3; Page->title(\"Static with title \$n\"); return <p>static {\$n}</p>; }\n",
        'lyn.json' => '{"navigation":"mpa"}',
    });
    my $c = Lyn::Compiler::FileCompiler->compile_file("$dir/ui/pages/search.lynp");
    is($c->{js_components}{Search} // '', '', 'the page is no island');
    unlike(join('', values %{ $c->{js_components} }), qr/Page->|Page\b/, 'no Perl in the JS');
    my $app = Lyn::Http::App->from_dir($dir, dev => 0);
    my $res = request($app, path => '/search', query_string => 'q=tea');
    like($res->body, qr{<title>Search: tea</title>}, 'the title is the server\'s');
    like($res->body, qr/data-pe-comp="Counter2"/, 'the counter is an island');
    unlike($res->body, qr/data-pe-comp="Search"/, 'the page is not');
    my $static = request($app, path => '/titled');
    like($static->body, qr{<title>Static with title 3</title>}, 'a static page with a title');
    unlike($static->body, qr/<script/, 'ships no JavaScript');
};

finding 'DC-04: a local changed after its my, from state, is a compile error; plain locals reach the browser' => sub {
    my $err = compile_error(<<'LYNP');
sub X() {
    my $items = state([1, 2, 3]);
    my $acc = 0;
    $acc += $_ for @{$items};
    return <div><button onClick={sub { $items = [ @{$items}, 4 ]; }}>add</button><pre>acc={$acc}</pre></div>;
}
LYNP
    like($err, qr/page\.lynp:5:.*\$acc can't be computed in the browser: it is changed after its my, on line 4/, 'says why and where');
    my $c = compiled(<<'LYNP');
sub X($start = 1) {
    my $items = state([1, 2, 3]);
    my $label = 'Total';
    $label .= ':';
    my $sum = sum(@{$items});
    return <div><button onClick={sub { $items = [ @{$items}, 4 ]; }}>add</button><pre>{$label . ' ' . $sum}</pre></div>;
}
LYNP
    like($c->{js_components}{X}, qr/p\.label/, 'a plain local is read from what the server sends');
    like($c->{perl_code}, qr/'p\.label' => \$label/, 'which the server sends with the props');
};

finding 'DC-05: SPA navigation hydrates the new page with its own state' => sub {
    my $pages = pages_of({
        layout => "sub Layout(\$children = undef) { my \$o = state(5); return (<div><a href=\"/b\">B</a><button id=\"lay\" onClick={sub { \$o++; }}>{\$o}</button><main>{\$children}</main></div>); }\n",
        index  => "sub Index() { my \$count = state(1); return <p><button id=\"a\" onClick={sub { \$count++; }}>{\$count}</button></p>; }\n",
        b      => "sub B() { my \$items = state(['x', 'y']); return <p><button id=\"b\" onClick={sub { \$items = [ \@{\$items}, 'z' ]; }}>{join(',', \@{\$items})}</button></p>; }\n",
        'lyn'  => '',
    }, '/', '/b');
    browser('the island of the new page', $pages, '/', <<'JS');
start();
$('#lay').click();
await settle();
assert.strictEqual($('#lay').textContent, '6');
await __lyn.navigate('/b');
await settle();
assert.strictEqual($('#b').textContent, 'x,y');
$('#b').click();
await settle();
assert.strictEqual($('#b').textContent, 'x,y,z', "B's state, not the old page's");
assert.strictEqual($('#lay').textContent, '6', 'the layout keeps its state');
JS
};

finding 'DC-06: child components in reactive markup render again' => sub {
    my $pages = pages_of({ index => <<'LYNP' }, '/');
sub Badge($label = 'x') { return <span class="badge">{uc($label)}</span>; }
sub Index() {
    my $items = state(['a', 'b']);
    return (<div id="cl">
        <button id="add" onClick={sub { $items = [ @{$items}, 'c' ]; }}>add</button>
        <p id="out">{map { <Badge label={$_} /> } @{$items}}</p>
        <p id="n"><Badge label={scalar(@{$items}) . ' items'} /></p>
    </div>);
}
LYNP
    browser('a list of them and one given state', $pages, '/', <<'JS');
start();
assert.strictEqual($('#out').textContent, 'AB');
$('#add').click();
await settle();
assert.strictEqual($('#out').textContent, 'ABC');
assert.strictEqual($('#n').textContent, '3 ITEMS');
assert.deepStrictEqual(reported, []);
JS
    like(compile_error(<<'LYNP'), qr/<Other> is not a component of this \.lynp file/, 'one of another file is a compile error');
sub X() { my $items = state([1]); return <p>{map { <Other n={$_} /> } @$items}</p>; }
LYNP
    like(compile_error(<<'LYNP'), qr/<Counter> has its own state/, 'one with state too');
sub Counter($n = 0) { my $c = state($n); return <b onClick={sub { $c++; }}>{$c}</b>; }
sub X() { my $items = state([1]); return <p>{map { <Counter n={$_} /> } @$items}</p>; }
LYNP
};

# ---------------------------------------------------------------------------------------------------------------
# The browser's Perl functions give what the server's give
# ---------------------------------------------------------------------------------------------------------------

{
    no warnings;
    my @SPRINTF = (
        ['%5.1f', 3.14159], ['%05.1f', 3.14159], ['%-6s|', 'ab'], ['%03d', 42], ['%+d', 42], ['%x', 255], ['%X', 255],
        ['%o', 8], ['%b', 5], ['%e', 1234.5], ['%g', 0.0001234], ['%.3e', 12345.678], ['%c', 65], ['%5s%%', 'ab'],
        ['%.0f', 2.5], ['%.0f', 3.5], ['%.2f', 0.125], ['%.2f', 2.675], ['%.2f', -0.125], ['%s|%5.2f|%03d', 'ab', 3.14159, 42],
        ['%#x', 255], ['%#o', 8], ['%-5d|', 3], ['%+05d', 3], ['%.3d', 7], ['%*d', 5, 3], ['%.*f', 2, 3.14159],
        ['%2$s %1$s', 'a', 'b'], ['%g', 1e15], ['%G', 1e-10], ['%#g', 1], ['%u', -1], ['%x', -1], ['%.1s', 'abc'],
        ['%s', 0.1 + 0.2], ['%d', '42abc'], ['%y'], ['%s %s', 'a'],
    );
    my @SPLIT = ([',', 'a,,b,,'], [',', ''], ['\|', 'x|y|z'], [',', 'a,b,c,d', 2], [',', 'a,b,,,', -1], [' ', '  a b  c '],
        ['', "\x{1F469}\x{200D}\x{1F469},\x{1F600},x"], ['(,)', 'a,b'], [',', ',a,b'], ['', 'abc', 2]);
    my @INC_ = ('az', 'Zz', 'a9', 'zz', '9', 'Az', 'zZ9', '', '09', '1.5', 'ab-1');
    my @RANGE = (['a', 'e'], ['aa', 'ad'], ['01', '10'], ['x', 'ab'], ['az', 'bc'], ['aaa', 'b'], [1, 5]);

    finding 'DC-07: sprintf' => sub {
        plan skip_all => 'node is not installed' unless $NODE;
        my $got = node_eval('return ' . $JS->encode(\@SPRINTF) . '.map((a) => pl.sprintf(...a));');
        my @want = map { my ($f, @a) = @$_; sprintf($f, @a) } @SPRINTF;
        for my $i (0 .. $#SPRINTF) {
            is($got->[$i], $want[$i], "sprintf('$SPRINTF[$i][0]', ...)");
        }
    };

    finding 'DC-08: split' => sub {
        plan skip_all => 'node is not installed' unless $NODE;
        my $got = node_eval('return ' . $JS->encode(\@SPLIT) . '.map(([p, s, l]) => pl.split(p, s, l));');
        for my $i (0 .. $#SPLIT) {
            my ($p, $s, $l) = @{ $SPLIT[$i] };
            my @want = defined $l ? split(/$p/, $s, $l) : $p eq ' ' ? split(' ', $s) : split(/$p/, $s);
            is_deeply($got->[$i], \@want, "split('$p', '$s'" . (defined $l ? ", $l" : '') . ')');
        }
    };

    finding 'DC-09: ++ on strings, and ranges' => sub {
        plan skip_all => 'node is not installed' unless $NODE;
        my $got = node_eval('return [' . $JS->encode(\@INC_) . '.map((v) => pl.str(pl.inc(v))), '
            . $JS->encode(\@RANGE) . '.map(([a, b]) => pl.range(a, b).map(pl.str))];');
        is_deeply($got->[0], [ map { my $x = $_; $x++; "$x" } @INC_ ], '$x++');
        is_deeply($got->[1], [ map { [ map {"$_"} $_->[0] .. $_->[1] ] } @RANGE ], 'A .. B');
        like(compiled("sub X() { my \$w = state('az'); return <b onClick={sub { \$w++; }}>{\$w}</b>; }\n")->{js_components}{X},
            qr/s\.w = __pe\.pl\.inc\(s\.w\)/, 'the handler uses it');
    };

    finding 'DC-10: characters are code points; ucfirst is titlecase' => sub {
        plan skip_all => 'node is not installed' unless $NODE;
        my $s = "\x{1F469}\x{200D}\x{1F469},\x{1F600},x";
        my $got = node_eval('const s = ' . $JS->encode($s) . '; return ['
            . 'pl.length(s), pl.substr(s, 1, 3), pl.index(s, "x"), pl.rindex(s, ","), pl.join("", pl.reverse(pl.split("", s))),'
            . 'pl.ucfirst("ǆungla"), pl.ucfirst("ßx"), pl.lc("ΣΑΣ"), pl.substr("abc", -5, 3), pl.substr("abc", 5)];');
        is_deeply($got, [ length($s), substr($s, 1, 3), index($s, 'x'), rindex($s, ','), join('', reverse(split('', $s))),
            ucfirst("\x{1C6}ungla"), ucfirst("\x{DF}x"), lc("\x{3A3}\x{391}\x{3A3}"), substr('abc', -5, 3), undef ],
            'length, substr, index, rindex, split, reverse, ucfirst, lc');
    };
}

finding 'decision 3 and 4: numbers as Perl writes them; text the server can read' => sub {
    plan skip_all => 'node is not installed' unless $NODE;
    my @n = (100000000000000.5, 100000000000001.5, -100000000000000.5, 0.1 + 0.2, 1 / 3, 1e21, 1.5e-7, 1234.5678);
    my $got = node_eval('return [' . $JS->encode(\@n) . '.map(php.strval), php.json({ a: "x\ud800y", b: "😀" })];');
    is_deeply($got->[0], [ map {"$_"} @n ], 'half-way values round to even, as %.15g');
    is($got->[1], qq({"a":"x\x{FFFD}y","b":"\x{1F600}"}), 'a lone surrogate is sent as U+FFFD');

    my $pages = pages_of({ index => <<'LYNP' }, '/');
sub Index() {
    my $big = state(9007199254740993);
    my $n = state(0);
    return <p><span id="big">{$big}</span><button id="inc" onClick={sub { $n++; }}>{$n}</button></p>;
}
LYNP
    like($pages->{'/'}{body}, qr{id="big"[^>]*><!--pe:t:\d+-->9007199254740993<}, 'the server writes all the digits');
    browser('hydration keeps the text the server wrote while its value is the same', $pages, '/', <<'JS');
start();
assert.strictEqual($('#big').textContent, '9007199254740993');
$('#inc').click();
await settle();
assert.strictEqual($('#inc').textContent, '1');
assert.strictEqual($('#big').textContent, '9007199254740993', 'another binding changed, not this one');
JS

    # Inside a block (a condition, a map) blocks.js adopts the server's text: an integer past 2^53 keeps its digits
    # there too (the browser writes it 9.00719925474099e+15), and so do a list's rows and text mixed with it. With
    # lyn.keepServerText off, as on every page (with hot reload too).
    $pages = pages_of({ index => <<'LYNP' }, '/');
sub Index() {
    my $big = state(9007199254740993);
    my $ids = state([9007199254740993, 9007199254740995]);
    my $show = state(1);
    my $n = state(0);
    my $z = state(0);
    return (<div>
        {$show ? <p id="in-cond">{$big}</p> : undef}
        {$show ? <p id="mixed">id {$big} of {$n} rows</p> : undef}
        {$show ? <p id="twice">{$z}{$z}</p> : undef}
        <ul>{map { <li>{$_}</li> } @$ids}</ul>
        <button id="inc" onClick={sub { $n++; }}>{$n}</button>
        <button id="z" onClick={sub { $z = 7; }}>z</button>
        <button id="set" onClick={sub { $big = 12; }}>set</button>
    </div>);
}
LYNP
    my $body = $pages->{'/'}{body};
    like($body, qr{id="in-cond"[^>]*>(?:<!--[^>]*-->)*9007199254740993<}, 'the server writes all the digits in the block');
    like($body, qr{id="mixed"[^>]*>id 9007199254740993 of 0 rows<}, 'and in text mixed with it');
    unlike($body, qr/keepServerText/, 'no page sets lyn.keepServerText');
    unlike(Lyn::Runtime::BrowserRuntime->runtime_tags(has_islands => 1, dev => 1), qr/keepServerText/, 'nor with hot reload');
    browser('hydration keeps the digits the server wrote inside a block', $pages, '/', <<'JS');
start();
await settle();
assert.strictEqual(__lyn.keepServerText, false);
assert.strictEqual($('#in-cond').textContent, '9007199254740993');
assert.strictEqual($('#mixed').textContent, 'id 9007199254740993 of 0 rows', 'mixed text keeps the digits');
assert.strictEqual($('#twice').textContent, '00', '{$z}{$z} with 0: one 0 each');
assert.deepStrictEqual($$('li').map((li) => li.textContent), ['9007199254740993', '9007199254740995']);
$('#inc').click();
await settle();
assert.strictEqual($('#inc').textContent, '1');
assert.strictEqual($('#in-cond').textContent, '9007199254740993', 'another value changed, not this one');
assert.strictEqual($('#mixed').textContent, 'id 9007199254740993 of 1 rows', 'only its own piece of mixed text changes');
assert.deepStrictEqual($$('li').map((li) => li.textContent), ['9007199254740993', '9007199254740995']);
$('#z').click();
await settle();
assert.strictEqual($('#twice').textContent, '77', 'each piece changes once');
$('#set').click();
await settle();
assert.strictEqual($('#in-cond').textContent, '12', 'its own value changed: the browser writes it');
assert.strictEqual($('#mixed').textContent, 'id 12 of 1 rows');
assert.deepStrictEqual(errors, []);
JS
};

finding 'DC-12: <textarea>, <script> and <style> get no markers' => sub {
    my $dir = app_dir({ 'ui/pages/index.lynp' => <<'LYNP' });
sub Index() {
    my $v = state("line1\n<b>x</b> & y");
    my $q = Page->query('q') // '';
    return (<div>
        <textarea id="ta">{$v}</textarea>
        <button onClick={sub { $v = $v . '!'; }}>x</button>
        <script type="application/json" id="js">{$q}</script>
        <style>{".x { content: '$q' }"}</style>
    </div>);
}
LYNP
    my $app = Lyn::Http::App->new(root => $dir, dev => 0);
    my $body = request($app, path => '/', query_string => 'q=%3C%2Fscript%3E%22%27')->body;
    like($body, qr{<textarea data-pe-e="\d+" id="ta">line1\n&lt;b&gt;x&lt;/b&gt; &amp; y</textarea>}, 'the textarea: its text, escaped');
    like($body, qr{<script type="application/json" id="js"><\\/script>"'</script>}, 'a script: raw, and </ can not close it');
    like($body, qr{<style>\.x \{ content: '<\\/script>"'' \}</style>}, 'a style too');
    my $c = Lyn::Compiler::FileCompiler->compile_file("$dir/ui/pages/index.lynp");
    like($c->{js_components}{Index}, qr/attr: "value", fn: \(s, p\) => \(s\.v\)/, 'the browser sets its value');
};

finding 'DC-13: a server function\'s answer is awaited before state is read' => sub {
    my $js = compiled(<<'LYNP')->{js_components}{X};
sub triple($x) { return $x * 3; }
sub X() {
    my $total = state(0);
    return <button onClick={sub { $total = $total + triple(1); }}>{$total}</button>;
}
LYNP
    like($js, qr/const __lyn_r0 = await __lyn\.callServer\("triple", \[1\]\); s\.total = \(__pe\.pl\.num\(s\.total\) \+ __pe\.pl\.num\(__lyn_r0\)\)/,
        'the call first, then the sum');
};

finding 'DC-14: a server function of another file is called on the server; one no file has is a compile error' => sub {
    my $api  = "sub wiz_review(\$n = 0) { return \$n + 1; }\n";
    my $page = "sub Index() { my \$r = state(0); return <button onClick={sub { \$r = wiz_review(\$r); }}>{\$r}</button>; }\n";
    my $check = sub (%files) { Lyn::Project->new(Lyn::Config->load(app_dir(\%files)))->check_all };
    my $res = $check->('ui/api/review.lynp' => $api, 'ui/pages/index.lynp' => $page);
    ok($res->{ok}, 'lynp check passes') or diag(explain($res->{diagnostics}));
    like(compiled($page)->{js_components}{Index}, qr/await __lyn\.callServer\("wiz_review", \[s\.r\]\)/,
        'the handler calls it on the server');
    my $dir = app_dir({ 'ui/api/review.lynp' => $api, 'ui/pages/index.lynp' => $page });
    my $rpc = request(Lyn::Http::App->new(root => $dir, dev => 0), method => 'POST', path => '/_lyn/rpc',
        body => '{"fn":"wiz_review","args":[1]}', headers => { 'content-type' => 'application/json', 'x-lyn-rpc' => '1' });
    like($rpc->body, qr/"result":2/, '... which answers');

    my $bad = $check->('ui/pages/index.lynp' => $page);
    like($bad->{diagnostics}[0]{message}, qr/wiz_review\(\) is not defined: it is not a sub of this \.lynp file, nor a server function/,
        'with no file that has it: a compile error, not a ReferenceError in the browser');
    like($bad->{diagnostics}[0]{file}, qr{ui/pages/index\.lynp\z}, '... in the file that calls it');
    like(compile_error("sub X() { my \$r = state(0); return <b onClick={sub { \$r++; }}>{wiz_review(\$r)}</b>; }\n"),
        qr/wiz_review\(\) runs on the server.*can't wait for it/, 'in markup the browser renders again: a compile error');
};

finding 'DC-28: $#array in JSX' => sub {
    is(compile_error(<<'LYNP'), '', 'compiles');
sub X() { my @cases = (1, 2, 3); return <ul>{map { <li>{$cases[$_]}</li> } 0 .. $#cases}</ul>; }
LYNP
};

finding 'decision 2: one island that fails leaves the others working' => sub {
    my $pages = pages_of({ index => <<'LYNP' }, '/');
sub Good() { my $n = state(0); return <button id="good" onClick={sub { $n++; }}>{$n}</button>; }
sub Bad() { my $n = state(0); return <button id="bad" onClick={sub { $n++; }}>{$n}</button>; }
sub Index() { return <div><Bad /><Good /></div>; }
LYNP
    my $body = $pages->{'/'}{body};
    my $scripts = () = $body =~ /<script data-lyn-components>/g;
    cmp_ok($scripts, '>=', 2, 'each component in a script of its own');
    $pages->{'/'}{body} =~ s/(__lyn\.register\("Bad", \{)/$1 events: [ { el: 1, event: "click", fn: (s, p) => { s.n = ; } } ], /;
    browser('a component whose code does not parse', $pages, '/', <<'JS');
start();
$('#good').click();
await settle();
assert.strictEqual($('#good').textContent, '1');
JS
};

# ---------------------------------------------------------------------------------------------------------------
# The server
# ---------------------------------------------------------------------------------------------------------------

my $API = <<'LYNP';
route('/api/echo', methods => ['POST']);
sub api_echo($req) { return { echo => $req->json }; }

route('/api/qs', methods => ['GET']);
sub api_qs($req) {
    my $name = $req->query('name');
    return { name => $name, len => length($name // ''), tags => [ $req->query_all('tag') ], tag => $req->query('tag') };
}

route('/api/items/:id', methods => ['GET']);
sub api_item($req, $id) { return { id => $id, len => length($id) }; }

route('/api/form', methods => ['POST']);
sub api_form($req) { return { s => $req->param('s'), len => length($req->param('s') // ''), all => [ $req->param_all('n') ] }; }

route('/api/upload', methods => ['POST']);
sub api_upload($req) { my $f = $req->file('doc'); return { name => $f->filename, len => length($f->filename), note => $req->param('note') }; }

route('/api/nums', methods => ['GET']);
sub api_nums($req) {
    my $inf = 9**9**9;
    return { inf => $inf, ninf => -$inf, nan => $inf - $inf, f => 0.1 + 0.2, big => 9007199254740993, third => 1 / 3 };
}
LYNP

my $SITE = {
    'ui/api/api.lynp'     => $API,
    'ui/pages/index.lynp' => "sub Index() { return <p>home</p>; }\n",
    'ui/pages/boom.lynp'  => "sub Boom() { die Lyn::ValidationError->new('Pick a later date.'); }\n",
};

finding 'DC-11: query, path, form and multipart text is decoded as UTF-8' => sub {
    my $app = Lyn::Http::App->new(root => app_dir($SITE), dev => 0);
    my $j = sub ($res) { $JSON->decode(encode_utf8($res->body)) };
    my $r = $j->(request($app, path => '/api/qs', query_string => 'name=J%C3%BCrgen+M%C3%BCller&tag=a&tag=b'));
    is($r->{name}, 'Jürgen Müller', 'query');
    is($r->{len}, 13, 'in characters');
    is_deeply($r->{tags}, ['a', 'b'], 'query_all (DC-17)');
    is($r->{tag}, 'b', 'query: the last');
    $r = $j->(request($app, path => encode_utf8('/api/items/été')));
    is_deeply($r, { id => 'été', len => 3 }, 'route parameters');
    $r = $j->(request($app, method => 'POST', path => '/api/form', body => 's=h%C3%A9llo&n=1&n=2',
        headers => { 'content-type' => 'application/x-www-form-urlencoded' }));
    is_deeply($r, { s => 'héllo', len => 5, all => [1, 2] }, 'form fields, param_all');
    my $mp = join("\r\n", '--XX', 'Content-Disposition: form-data; name="note"', '', encode_utf8('naïve'),
        '--XX', encode_utf8('Content-Disposition: form-data; name="doc"; filename="résumé.txt"'), 'Content-Type: text/plain', '', 'hi', '--XX--', '');
    $r = $j->(request($app, method => 'POST', path => '/api/upload', body => $mp,
        headers => { 'content-type' => 'multipart/form-data; boundary=XX' }));
    is_deeply($r, { name => 'résumé.txt', len => 10, note => 'naïve' }, 'multipart field and file name');
    $r = $j->(request($app, path => '/api/qs', query_string => 'name=%FF%C3'));
    is($r->{name}, "\x{FFFD}\x{FFFD}", 'bytes that are not UTF-8 are U+FFFD');
};

finding 'DC-15: NaN and Infinity are null in JSON; numbers keep their digits' => sub {
    my $app = Lyn::Http::App->new(root => app_dir($SITE), dev => 0);
    my $body = request($app, path => '/api/nums')->body;
    my $r = $JSON->decode($body);
    is_deeply([ @$r{qw(inf ninf nan)} ], [ undef, undef, undef ], 'null');
    like($body, qr/"f":0\.30000000000000004\b/, 'a float in its shortest round-trip form');
    like($body, qr/"big":9007199254740993\b/, 'an integer as it is');
    like($body, qr/"third":0\.3333333333333333\b/, '1/3');
};

finding 'DC-16, DC-25: a bad JSON body is a 400 everywhere; too big is a 413' => sub {
    my $dir = app_dir({ %$SITE, 'lyn.json' => '{"max_json_body": 1000}' });
    my $app = Lyn::Http::App->from_dir($dir, dev => 0);
    my $post = sub ($body, $path = '/api/echo', %h) {
        request($app, method => 'POST', path => $path, body => $body, headers => { 'content-type' => 'application/json', %h });
    };
    for my $bad ('{', '[1,2,]', '{"lone":"\ud800"}') {
        my $res = $post->($bad);
        is($res->status, 400, "$bad: 400");
        is($res->body, '{"error":"Invalid JSON body"}', '... with a JSON error');
    }
    my $deep = $post->(('[' x 65) . (']' x 65));
    is($deep->status, 400, 'nested deeper than 64: 400');
    like($deep->body, qr/nested deeper than 64 levels/, '... saying so');
    is($post->(('[' x 64) . (']' x 64))->status, 200, '64 levels are fine');
    is($post->('')->status, 200, 'no body is no JSON (undef), not an error');
    my $big = $post->('{"s":"' . ('x' x 2000) . '"}');
    is($big->status, 413, 'a body over max_json_body: 413');
    like($big->body, qr/too large/, '... saying so');
    my $rpc = $post->('{', '/_lyn/rpc', 'x-lyn-rpc' => '1');
    is($rpc->status, 400, 'RPC: 400 too');
    like($rpc->body, qr/Invalid JSON body/, '... the same message');
    is($JSON->decode($post->('{"n":123456789012345678901234567890}')->body)->{echo}{n}, 1.23456789012346e+29,
        'a number too big for an integer is a float, not a string');
};

finding 'decision 7: deep recursion renders, and a too-deep JSON body is a 400 (above)' => sub {
    my $dir = app_dir({ 'ui/pages/index.lynp' => <<'LYNP' });
sub Node($n = 0) { return $n > 0 ? <i><Node n={$n - 1} /></i> : <b>end</b>; }
sub Index() { return <div><Node n={3000} /></div>; }
LYNP
    my @warned;
    local $SIG{__WARN__} = sub { push @warned, @_ };
    my $res = request(Lyn::Http::App->new(root => $dir, dev => 0), path => '/');
    is($res->status, 200, 'a component 3000 levels deep renders');
    is(scalar(() = $res->body =~ /<i>/g), 3000, '... all of it');
};

finding 'DC-30: a validation error in a page is an HTML page' => sub {
    my $app = Lyn::Http::App->new(root => app_dir($SITE), dev => 0);
    my $res = request($app, path => '/boom', headers => { accept => 'text/html' });
    is($res->status, 422, 'status 422');
    like($res->header('content-type'), qr{text/html}, 'HTML');
    like($res->body, qr/Pick a later date\./, 'with its message');
    my $api = request($app, path => '/boom', headers => { accept => 'application/json' });
    like($api->header('content-type'), qr{json}, 'JSON to a client that asks for it');
};

finding 'DC-18, DC-19: lynp serve runs app.psgi, whose middleware compiles' => sub {
    require Lyn::Cli;
    my $dir = tempdir(CLEANUP => 1);
    {
        local *STDOUT;
        open STDOUT, '>', '/dev/null';
        Lyn::Cli->run('new', "$dir/app");
    }
    my $psgi = "$dir/app/app.psgi";
    open my $fh, '<', $psgi or die $!;
    my $src = do { local $/; <$fh> };
    close $fh;
    like($src, qr/use feature 'signatures'/, 'the scaffolded app.psgi has signatures');
    $src =~ s{\$app->to_psgi;}{\$app->use(sub (\$req, \$next) { my \$res = \$next->(\$req); \$res->set_header('X-Mw', 'yes'); \$res });\n\$app->to_psgi;};
    write_file($psgi, $src);
    my ($app) = do { local *STDOUT; open STDOUT, '>', '/dev/null'; Lyn::Cli::_serve_app("$dir/app") };
    is(ref $app, 'CODE', 'serve gets the PSGI app');
    my $res = $app->({ REQUEST_METHOD => 'GET', PATH_INFO => '/', QUERY_STRING => '', 'psgi.input' => do { open my $in, '<', \''; $in } });
    my %h = @{ $res->[1] };
    is($h{'X-Mw'}, 'yes', 'with its middleware');
};

finding 'DC-20: csrf_field() gives a form its _token' => sub {
    my $dir = app_dir({
        'ui/pages/index.lynp' => "sub Index() { return <form method=\"post\" action=\"/api/form\">{csrf_field()}<input name=\"s\" /></form>; }\n",
        'ui/api/api.lynp'     => $API,
    });
    my $app = Lyn::Http::App->new(root => $dir, dev => 0);
    $app->use(Lyn::Auth->csrf_middleware);
    my $res = request($app, path => '/');
    my ($token) = $res->body =~ /<input type="hidden" name="_token" value="([^"]+)">/;
    ok($token, 'the form has the token');
    my ($cookie) = join("\n", $res->cookies) =~ /XSRF-TOKEN=([^;]+)/;
    is($cookie, $token, 'the one of the cookie');
    my $post = request($app, method => 'POST', path => '/api/form', body => "s=x&_token=$token",
        headers => { 'content-type' => 'application/x-www-form-urlencoded', cookie => "XSRF-TOKEN=$cookie" });
    is($post->status, 200, 'the form posts');
};

finding 'DC-21, DC-22: lib/ is on @INC, check runs bootstrap.pl, and lib/ and lyn.json reload' => sub {
    my $dir = app_dir({
        'lib/DcTop.pm'          => "package DcTop; sub msg { 'v1' } 1;\n",
        'bootstrap.pl'          => "\$main::DC_BOOT = (\$main::DC_BOOT // 0) + 1;\n1;\n",
        'ui/pages/index.lynp'   => "use DcTop;\nsub Index() { return <p id=\"m\">{DcTop::msg()}</p>; }\n",
        'lyn.json'              => '{"title":"First"}',
    });
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    like(request($app, path => '/')->body, qr{<p id="m">v1</p>}, 'a module of lib/');
    ok(do { no warnings "once"; $main::DC_BOOT }, "bootstrap.pl ran");
    like(request($app, path => '/')->body, qr{<title>First</title>}, 'lyn.json title');
    sleep 1;
    write_file("$dir/lib/DcTop.pm", "package DcTop; sub msg { 'v2' } 1;\n");
    write_file("$dir/lyn.json", '{"title":"Second"}');
    my $body = request($app, path => '/')->body;
    like($body, qr{<p id="m">v2</p>}, 'lib/ reloads');
    like($body, qr{<title>Second</title>}, 'lyn.json reloads');

    require Lyn::Project;
    # (bootstrap.pl runs once per process: lynp check is a process of its own)
    my $bad = app_dir({ 'bootstrap.pl' => "die 'boot failed';\n", 'ui/pages/index.lynp' => "sub Index() { return <p>x</p>; }\n" });
    my $p = Lyn::Project->new(Lyn::Config->load($bad));
    my $diags = $p->check_all->{diagnostics};
    ok((grep { ($_->{message} // '') =~ /boot failed/ } @$diags), 'lynp check reports bootstrap.pl errors')
        or diag explain $diags;
};

finding 'DC-23: AppTester assertions are TAP tests' => sub {
    my $dir = app_dir($SITE);
    my $t = "$dir/t.t";
    write_file($t, <<"T");
use Test::More;
use Lyn::Testing::AppTester;
my \$t = Lyn::Testing::AppTester->from_dir('$dir');
\$t->get('/')->assert_ok->assert_see('home');
\$t->get('/api/qs?name=ab')->assert_json_path('len', 2);
done_testing;
T
    my $out = `$^X -I$ROOT/lib $t 2>&1`;
    is($? >> 8, 0, 'the documented test file passes') or diag $out;
    like($out, qr/^ok 1 - /m, 'with a TAP line each');
    like($out, qr/^1\.\.3$/m, 'three tests');
    write_file($t, "use Test::More;\nuse Lyn::Testing::AppTester;\nmy \$t = Lyn::Testing::AppTester->from_dir('$dir');\n"
        . "\$t->get('/api/qs?name=ab')->assert_json_path('len', 3);\ndone_testing;\n");
    $out = `$^X -I$ROOT/lib $t 2>&1`;
    isnt($? >> 8, 0, 'a failing one fails');
    like($out, qr/^not ok 1 - .*len/m, 'as a TAP failure');
};

finding 'DC-24: the runtime\'s asset version changes with the runtime' => sub {
    my $v = Lyn::Runtime::BrowserRuntime->version;
    like($v, qr/\A[0-9a-f]{12}\z/, "not 'dev': $v");
};

done_testing;
