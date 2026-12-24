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

# if/elsif/else, unless and postfix if in a component's body: what they assign, return and set on the page updates in
# the browser when state changes, as the server would render it (docs/components.md, "Conditions: `if`"). What the
# compiler can't follow is a compile error, and what the server ruled out is nowhere in the page.

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'conditions-test-secret-0123456789abcdef';

my ($NODE) = grep { -x $_ } map { "$_/node" } split /:/, $ENV{PATH} // '';
my $DIST = "$FindBin::Bin/../runtime/dist";
my $JSON = JSON::PP->new->utf8->canonical->allow_nonref;

# What the components here ask the server: the visitor, the first value of $n, and data worth hiding
our ($ADMIN, $N) = (0, 0);
our @CALLED;
{
    package T;
    sub admin { return $main::ADMIN }
    sub n { return $main::N }
    sub secret { my ($name) = @_; push @main::CALLED, $name // 'secret'; return 'TOP-' . uc($name // 'secret') }
}

sub write_file ($path, $content) {
    make_path(dirname($path));
    open my $fh, '>:encoding(UTF-8)', $path or die "$path: $!";
    print $fh $content;
    close $fh;
}

sub app_of ($files) {
    my $dir = tempdir(CLEANUP => 1);
    write_file("$dir/ui/pages/$_.lynp", $files->{$_}) for keys %$files;
    return Lyn::Http::App->new(root => $dir, dev => 0);
}

# The same for a subtest, which fails with the compile error
sub may_compile ($files) { return eval { app_of($files) } // do { fail("compiles: $@"); undef } }

sub body ($app, $path = '/') {
    my $res = $app->handle(Lyn::Http::Request->new(path => $path));
    return $res->status == 200 ? $res->body : 'HTTP ' . $res->status . ': ' . $res->body;
}

sub page ($body) { return { status => 200, headers => { 'Content-Type' => 'text/html; charset=utf-8' }, body => $body } }

sub compile_error ($src) {
    local $@;
    return eval { Lyn::Compiler::FileCompiler->compile_source($src, file => 'page.lynp'); 1 } ? '' : "$@";
}
sub js_of ($src, $name = 'X') { return eval { Lyn::Compiler::FileCompiler->compile_source($src, file => 'page.lynp')->{js_components}{$name} } // "$@" }

# Runs a scenario in the fake browser (t/js/fake-browser.cjs) on IN.pages
sub browser ($name, $in, $scenario) {
    SKIP: {
        skip 'node is not installed', 1 unless $NODE;
        my $dir = tempdir(CLEANUP => 1);
        open my $fh, '>:raw', "$dir/scenario.cjs" or die $!;
        print $fh 'const IN = ', $JSON->encode({ lib => "$FindBin::Bin/js/fake-browser.cjs", dist => $DIST, %$in }), ";\n", <<'JS', "(async () => {\n", $scenario, <<'JS';
const assert = require('assert');
const { installBrowser, settle, serialize } = require(IN.lib);
const reported = [];
console.error = (...a) => reported.push(a.map(String).join(' '));
let b;
const $ = (q) => b.$(q);
// What a page shows: its <main> without the compiler's markers, and its title
const seen = () => serialize($('main')).replace(/<!--[\s\S]*?-->/g, '').replace(/ data-pe-[a-z-]+(="[^"]*")?/g, '') + ' | ' + document.title;
const open = (page, start = true) => { b = installBrowser({ '/': page }, '/'); if (start) b.start(IN.dist); };
const click = async (q) => { $(q).click(); await settle(); };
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

# $n is a context variable here, so the layout's buttons set it whatever the page returns
my $LAYOUT = <<'LYNP';
sub Layout($children = undef) {
    my $n = context('n', T::n());
    return <div>
        <button id="n0" onClick={sub { $n = 0; }}>0</button>
        <button id="n1" onClick={sub { $n = 1; }}>1</button>
        <button id="n2" onClick={sub { $n = 2; }}>2</button>
        <button id="n3" onClick={sub { $n = 3; }}>3</button>
        <main>{$children}</main>
    </div>;
}
LYNP

# The component body must show in the browser, for each $n and coming from any other $n, what the server renders for it
sub same_as_server ($name, $code, $more = '') {
    subtest $name => sub {
        my $app = eval { app_of({ layout => $LAYOUT, index => "${more}sub Index() {\n    my \$n = context('n', T::n());\n$code\n}\n" }) };
        return fail("compiles: $@") unless $app;
        my @pages;
        for my $n (0 .. 3) {
            local $N = $n;
            push @pages, page(body($app));
        }
        my %shown = map { ($_->{body} =~ m{<main>(.*)</main>}s ? $1 =~ s/<!--.*?-->//gsr : $_->{body}) => 1 } @pages;
        cmp_ok(scalar(keys %shown), '>', 1, 'it depends on $n');
        browser('the browser shows what the server renders', { pages => \@pages }, <<'JS');
const want = IN.pages.map((page) => { open(page, false); return seen(); });
for (const from of [0, 1, 2, 3]) {
    open(IN.pages[from]);
    await settle();
    assert.strictEqual(seen(), want[from], 'hydrated at ' + from);
    for (const to of [1, 0, 2, 3, 1, 3, 0, from]) {
        await click('#n' + to);
        assert.strictEqual(seen(), want[to], 'from ' + from + ', now ' + to);
    }
}
assert.deepStrictEqual(reported, []);
JS
    };
}

# ---------------------------------------------------------------------------------------------------------------
# Values
# ---------------------------------------------------------------------------------------------------------------

same_as_server 'values: if without else', <<'LYNP';
    my $label = 'zero';
    if ($n > 0) {
        $label = 'some';
    }
    return <p title={$label}>{$label}</p>;
LYNP

same_as_server 'values: if/elsif/else, without a value before', <<'LYNP';
    my $label;
    if ($n == 0) { $label = 'zero'; }
    elsif ($n == 1) { $label = 'one'; }
    else { $label = "many ($n)"; }
    return <p>{$label}</p>;
LYNP

same_as_server 'values: unless/elsif/else', <<'LYNP';
    my ($label, $more) = ('none');
    unless ($n) { $label = 'zero'; } elsif ($n > 2) { $label = 'three'; } else { $more = 'between'; }
    return <p>{$label} {$more // 'nothing'}</p>;
LYNP

same_as_server 'values: postfix if and unless, and/or', <<'LYNP';
    my $label = 'zero';
    $label = 'some' if $n > 0;
    $label = 'lots' unless $n < 3;
    my $odd = 'even';
    $n % 2 and $odd = 'odd';
    my $high = 'high';
    $n > 1 or $high = 'low';
    my $only = 'two' if $n == 2;
    return <p>{$label} {$odd} {$high} {$only // '-'}</p>;
LYNP

same_as_server 'values: nested, one built on another, read between two assignments', <<'LYNP';
    my $label = 'a';
    my $before = "[$label]";
    if ($n > 0) {
        my $inner = "$label/$n";
        if ($n > 1) { $label = $inner . '!'; } else { $label = 'b'; }
        $before = "<$before$label>";
    }
    my $all = $before . $label;
    $label = uc($label) if $n == 3;
    return <p>{$all}: {$label}</p>;
LYNP

same_as_server 'values: whether a list has any', <<'LYNP';
    my $rows = [ grep { $_ < $n } (0, 2) ];
    my %by;
    %by = (a => 1) if $n > 1;
    my $label = 'none';
    if (@{$rows} > 1) { $label = 'two'; } elsif (@$rows) { $label = 'one'; }
    my $empty = !@{$rows} ? 'empty' : 'not empty';
    unless (%by) { $empty = "$empty, no hash"; }
    return <p>{$label} {$empty} {@{$rows} ? 'some' : 'nothing'}</p>;
LYNP

same_as_server 'values: markup, lists and hashes', <<'LYNP';
    my $panel = <i>none</i>;
    my @rows = ('x');
    my %by = (a => 1);
    my $list = [];
    if ($n > 1) {
        $panel = <b class={"n$n"}>{$n} of them</b>;
        @rows = ('y', $n);
        %by = (a => $n * 2);
        $list = [ map { $_ * $n } (1, 2) ];
    }
    return <div>{$panel}<u>{join(',', @rows)}</u><s>{$by{a}}</s>{map { <em>{$_}</em> } @$list}</div>;
LYNP

same_as_server 'values: conditions of state and what the server knows', <<'LYNP';
    my $admin = T::admin();
    my $limit = 1 + 1;
    my $label = 'x';
    if ($n && !$admin) { $label = 'guest'; }
    if (not $admin and $n >= $limit) { $label .= ''; $label = 'limit' } elsif ($admin || $n == 1) { $label = 'one'; }
    my $text = $label;
    return <p>{$text}</p>;
LYNP

# ---------------------------------------------------------------------------------------------------------------
# Returns
# ---------------------------------------------------------------------------------------------------------------

same_as_server 'returns: if (...) { return } return', <<'LYNP';
    if ($n > 1) { return <b>{$n} is many</b>; }
    return <p>{$n} is few</p>;
LYNP

same_as_server 'returns: if/else as the last statement', <<'LYNP';
    if ($n > 1) { return <b>many</b> } else { return <p>few: {$n}</p> }
LYNP

same_as_server 'returns: elsif, nested, unless, and values on the way', <<'LYNP';
    my $word = 'start';
    if ($n == 0) {
        return <p>zero</p>;
    } elsif ($n == 1) {
        $word = 'one';
    } else {
        unless ($n == 3) { return <section>two<i>{$word}</i></section>; }
        $word = 'three';
    }
    return <p title={$word}><b>{$word}</b></p>;
LYNP

same_as_server 'returns: postfix, nothing, undef, text and a fragment', <<'LYNP';
    return if $n == 0;
    return (<p>one</p>) if $n == 1;
    return undef unless $n == 3;
    return <><i>a</i>{$n}<b>c</b></>;
LYNP

same_as_server 'returns: the last statement without return', <<'LYNP';
    my $label = 'zero';
    $label = 'some' if $n;
    <p>{$label}</p>
LYNP

same_as_server 'returns: a ternary of markup, and a value of a list', <<'LYNP';
    my $row = $n > 1 ? 'big' : 'small';
    return $n > 2 ? <ul>{map { <li>{$_}{$row}</li> } 1 .. $n}</ul> : <p>{$row}</p>;
LYNP

same_as_server 'a component the browser renders, with ifs of its own', <<'LYNP', <<'BADGE';
    return <div><Badge v={$n} />{map { <Badge v={$_} /> } (1, $n)}</div>;
LYNP
sub Badge($v = 0) {
    my $label = 'zero';
    $label = 'some' if $v > 0;
    if ($v > 2) { return <b>{$label}, many</b>; } elsif ($v == 2) { return <u>{$label}</u>; }
    return <i>{$label}</i>;
}
BADGE

browser('handlers work in each return, and see the values there', { pages => [ page(eval { body(app_of({ index => <<'LYNP' })) } // "$@") ] }, <<'JS');
sub Index() {
    my $n = state(0);
    my $log = state('');
    my $label = 'none';
    $label = "some $n" if $n > 0;
    my $note = sub { $log = "$log<$label>"; };
    if ($n > 1) {
        return <main><button id="back" onClick={sub { $n = 0; $log = $label; }}>back</button><i id="log">{$log}</i></main>;
    }
    return <main><button id="inc" onClick={sub { $n++; }}>{$n}</button><u id="note" onClick={$note}>{$label}</u><i id="log">{$log}</i></main>;
}
LYNP
open(IN.pages[0]);
await settle();
await click('#note');
assert.strictEqual($('#log').textContent, '<none>');
await click('#inc');
await click('#note');
assert.strictEqual($('#log').textContent, '<none><some 1>', 'a handler reads the value of now');
await click('#inc');
assert.strictEqual($('#inc'), null, 'the other return');
await click('#back');
assert.strictEqual($('#note').textContent, 'none', 'and back');
await click('#inc');
assert.strictEqual($('#inc').textContent, '1', 'with handlers that work');
assert.deepStrictEqual(reported, []);
JS

same_as_server 'values: a value declared in the condition', <<'LYNP';
    my $names = { 1 => 'one', 3 => 'three' };
    my $label = 'none';
    if (my $name = $names->{$n}) { $label = "is $name"; } elsif ($n == 2) { $label = 'two'; }
    return <p>{$label}</p>;
LYNP

same_as_server 'values: a value declared in the condition, before a return', <<'LYNP';
    my $names = { 1 => 'one', 3 => 'three' };
    if (my $name = $names->{$n}) { return <b>{$name}</b>; }
    return <p>none for {$n}</p>;
LYNP

same_as_server 'values: a block of its own', <<'LYNP';
    my $label = 'zero';
    {
        my $word = 'some';
        $label = "$word $n" if $n > 1;
    }
    return <p>{$label}</p>;
LYNP

same_as_server 'values: several declared or set at once', <<'LYNP';
    my ($a1, $b1) = ($n * 2, "n$n");
    my ($c1, $d1) = ('c', 'd');
    if ($n > 1) { ($c1, $d1) = ($b1, $a1); }
    return <p title={$c1}>{$a1} {$b1} {$c1} {$d1}</p>;
LYNP

same_as_server 'values: comments and quotes with braces in them', <<'LYNP';
    my $label = '{zero';    # it's a "comment" with a { and an if (
    if ($n > 1) {
        # } not the end
        $label = "big } \"$n\" ";
    }
    return <p>{$label}</p>;
LYNP

same_as_server 'Page->title(undef) leaves the title', <<'LYNP';
    Page->title('Few');
    Page->title($n > 1 ? "Many: $n" : undef);
    return <p>{$n}</p>;
LYNP

same_as_server 'Page->title of a value that can be undef', <<'LYNP';
    my $title;
    $title = "Three" if $n == 3;
    Page->title($title);
    return <p>{$n}</p>;
LYNP

same_as_server 'a component the browser renders calls subs of the file', <<'LYNP', <<'MORE';
    return <div><Price v={$n} />{map { <Price v={$_} /> } (1, $n)}</div>;
LYNP
sub twice($v) { return $v * 2; }
sub money($v) { return '$' . twice($v) . '.00'; }
sub Price($v = 0) {
    my $text = money($v);
    return $v > 2 ? <b>{$text}</b> : <i>{$text}</i>;
}
MORE

same_as_server 'fragments in markup that follows state', <<'LYNP';
    return <div><><i>{$n}</i> and <><b>{$n + 1}</b></></>{$n > 1 ? <><u>a</u>{$n}</> : <></>}</div>;
LYNP

same_as_server 'conditions: several tests of a list, a text and a number', <<'LYNP';
    my $rows = [ map { { id => $_ } } 1 .. $n ];
    my $text = 'x' x $n;
    my @out;
    @out = ('some') if @$rows && length($text) > 1;
    my $k = scalar(@$rows) == 3 ? 'three' : defined($rows->[0]) ? 'has one' : 'empty';
    my $z = $text eq 'xx' || !@{$rows} ? 'yes' : 'no';
    if (!$text) { $k .= ''; $k = 'no text'; }
    return <p>{join('+', @out)} {$k} {$z}</p>;
LYNP

same_as_server 'a permission in markup the browser renders', <<'LYNP';
    my $what = 'nobody.has.this';
    return <ul>{map { <li><b permission="nobody.has.this">{$_}</b><i permission={$what}>{$n}</i>{$_ * $n}</li> } 1 .. 2}</ul>;
LYNP

# ---------------------------------------------------------------------------------------------------------------
# The page's title, head and redirect
# ---------------------------------------------------------------------------------------------------------------

same_as_server 'Page->title in branches', <<'LYNP';
    Page->title('Few');
    if ($n == 2) { Page->title("Two: $n"); }
    Page->title('Three') if $n == 3;
    return <p>{$n}</p>;
LYNP

same_as_server 'Page->title only sometimes: the title from before comes back', <<'LYNP';
    if ($n > 1) { Page->title("Many: $n"); }
    return <p>{$n}</p>;
LYNP

same_as_server 'Page->title after a return applies only while that return does not', <<'LYNP';
    if ($n > 1) { return <b>many</b>; }
    Page->title("Few: $n");
    return <p>few</p>;
LYNP

{
    my $js = js_of(<<'LYNP');
sub X() {
    my $n = state(0);
    if ($n > 3) { Page->redirect('/done'); }
    Page->head('<meta name="n" content="1">') if $n;
    return <p onClick={sub { $n++; }}>{$n}</p>;
}
LYNP
    like($js, qr/\{ kind: "redirect", fn: \(s, p\) => \(\(__pe\.pl\.num\(s\.n\) > 3\) \? \("\/done"\) : \(null\)\)/, 'Page->redirect in an if goes there in the browser too');
    like($js, qr/\{ kind: "head", fn: \(s, p\) => \(__pe\.pl\.truthy\(s\.n\) \? \("<meta [^>]*>"\) : \(null\)\)/, 'and Page->head');
}

# ---------------------------------------------------------------------------------------------------------------
# Every return is an island; what state doesn't decide stays the server's
# ---------------------------------------------------------------------------------------------------------------

subtest 'props choose the return: each one comes alive' => sub {
    my $app = may_compile({ index => <<'LYNP' }) or return;
sub Index() {
    my $n = state(1);
    if (T::admin()) {
        return <main><button id="b" onClick={sub { $n += 10; }}>admin {$n}</button></main>;
    } else {
        return <main><button id="b" onClick={sub { $n += 1; }}>guest {$n}</button></main>;
    }
}
LYNP
    my ($guest, $admin) = map { local $ADMIN = $_; page(body($app)) } 0, 1;
    like($_->{body}, qr/<main data-pe-id="i1"/, 'the element itself is the island') for $guest, $admin;
    browser('both work', { pages => [ $guest, $admin ] }, <<'JS');
for (const [i, want] of [[0, 'guest 2'], [1, 'admin 11']]) {
    open(IN.pages[i]);
    await settle();
    await click('#b');
    assert.strictEqual($('#b').textContent, want);
}
assert.deepStrictEqual(reported, []);
JS
};

subtest 'an if on props only adds no JavaScript' => sub {
    my $c = Lyn::Compiler::FileCompiler->compile_source(<<'LYNP', file => 'page.lynp');
sub X($big = 0) {
    my $label = 'small';
    $label = 'big' if $big;
    if ($big > 1) { return <b>{$label}</b>; } else { return <p>{$label}</p>; }
}
LYNP
    is($c->{js_components}{X}, '', 'no code');
    ok(!$c->{meta}{X}{interactive}, 'no island');
    unlike($c->{perl_code}, qr/register_island/, 'plain HTML');
};

# ---------------------------------------------------------------------------------------------------------------
# What the server ruled out is not in the page
# ---------------------------------------------------------------------------------------------------------------

# $code with $n = state, $admin = whether an admin asks. For a guest the whole response must not have TOP-SECRET, for
# an admin it must (or it shows only after a click: then it is in the island's data).
sub guarded ($name, $code, %o) {
    subtest $name => sub {
        my $app = eval { app_of({ index => "sub Index() {\n    my \$n = state(T::n());\n    my \$admin = T::admin();\n$code\n}\n" }) };
        return fail("compiles: $@") unless $app;
        for my $n (0, 1) {
            local $N = $n;
            my ($guest, $admin) = map { local $ADMIN = $_; body($app) } 0, 1;
            unlike($guest, qr/TOP-/, "n=$n: a guest's page does not have it");
            unlike($guest, qr/\A(?:HTTP)/, 'and is a page');
            like($admin, qr/TOP-SECRET/, "n=$n: an admin's page has it") unless $o{admin_only_at} && !$n;
            browser("n=$n: both work in the browser", { pages => [ page($guest), page($admin) ] }, <<'JS') unless $o{no_click};
for (const page of IN.pages) {
    open(page);
    await settle();
    const first = seen();
    for (let i = 0; i < 2; i++) if ($('#b')) await click('#b');
    assert.strictEqual(seen(), first, 'there and back');
    assert.deepStrictEqual(reported, []);
}
JS
        }
    };
}
my $BUTTON = '<main><button id="b" onClick={sub { $n = $n ? 0 : 1; }}>open</button></main>';

guarded 'a guard before what state opens', <<"LYNP";
    my \$secret = T::secret();
    if (!\$admin) { return <main><button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>denied {\$n}</button></main>; }
    if (\$n) { return <main><p id="b" onClick={sub { \$n = 0; }}>{\$secret}</p></main>; }
    return $BUTTON;
LYNP

guarded 'a value assigned for an admin', <<"LYNP";
    my \$secret = T::secret();
    my \$label = 'nothing';
    if (\$admin) { \$label = \$secret; }
    return <main><button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>{\$n ? \$label : 'open'}</button></main>;
LYNP

for my $cond ('$admin && $n', '$n && $admin', '$n and $admin', '($n == 1) && ($admin)', '!(!$admin || !$n)', '$n && T::admin()') {
    guarded "if ($cond) { return }", <<"LYNP";
    my \$secret = T::secret();
    if ($cond) { return <main><p id="b" onClick={sub { \$n = 0; }}>{\$secret}</p></main>; }
    return $BUTTON;
LYNP
    guarded "if ($cond) { a value }", <<"LYNP";
    my \$secret = T::secret();
    my \$label = '-';
    \$label = "<\$secret>" if $cond;
    return <main><button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>{\$label}</button></main>;
LYNP
}

# The same conditions held in variables, and negated
for my $held (
    ['a condition in a variable', 'my $show = $admin && $n > 0;', 'if ($show)'],
    ['the other order', 'my $show = $n > 0 && $admin;', 'if ($show)'],
    ['one the server calls something for', 'my $show = $n && T::admin();', 'if ($show)'],
    ['a negated one', 'my $hide = !$admin || $n == 0;', 'if (!$hide)'],
    ['unless', 'my $hide = (not $admin) || !$n;', 'unless ($hide)'],
    ['unless (... || ...)', '', 'unless (!$admin || $n == 0)'],
    ['not (... or ...)', '', 'if (not (!$admin or $n == 0))'],
    ['!(... || ...)', '', 'if (!(!$admin || $n == 0))'],
    ['!!', '', 'if (!!($admin && $n))'],
    ['a variable that holds another', 'my $show = $admin && $n; my $open = $show && 1 + 1; my $no = !$open;', 'if (!$no)'],
    ['with more beside it', 'my $show = $admin && $n;', 'if ($show && $n == 1)'],
    ['a ?:', 'my $show = $admin ? $n : 0;', 'if ($show)'],
    ['one given in an if', 'my $show = 0; if ($admin) { $show = 1 if $n; }', 'if ($show)'],
    ['one given in an if/else', 'my $show; if ($n && $admin) { $show = 1; } else { $show = 0; }', 'if ($show)'],
) {
    my ($what, $my, $if) = @$held;
    guarded "held: $what, return", <<"LYNP";
    my \$secret = T::secret();
    $my
    $if { return <main><p id="b" onClick={sub { \$n = 0; }}>{\$secret}</p></main>; }
    return $BUTTON;
LYNP
    guarded "held: $what, value", <<"LYNP";
    my \$secret = T::secret();
    $my
    my \$label = '-';
    $if { \$label = "<\$secret>"; }
    return <main><button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>{\$label}</button></main>;
LYNP
}

# The same flags, tested another way than `if ($show)`
for my $flag (
    ['my $show = $n > 0; $show = 0 unless $admin;', '$show == 1', '$show != 0', '1 == $show', '0 != $show', '!($show == 0)', '$show > 0', '$show && $show == 1',
        '($show // 0) == 1', 'length $show && $show'],
    ['my $show = 0; if ($admin) { $show = $n > 0; }', '$show == 1', '$show != 0'],
    ['my $show; if ($admin) { $show = $n if $n; }', 'defined $show', 'defined($show)', '!(!defined $show)', 'not !defined($show)', '$show // 0'],
    ['my $show = $admin && $n > 0;', '$show == 1', '$show != 0', '($n && $admin) == 1'],
    ['my $show = !(!$admin || !$n);', '$show == 1', '$show != 0'],
    ['my $show = $admin ? $n : 0;', '$show == 1', '0 != $show'],
    ['my $show = $n && T::admin();', '$show == 1', '$show != 0'],
    ['my $hide = !$n; $hide = 1 if !$admin;', '$hide == 0', '$hide != 1', '!$hide'],
    [q{my $mode = 'guest'; if ($admin) { $mode = $n ? 'admin' : 'idle'; }}, q{$mode eq 'admin'}, q{'admin' eq $mode}, q{$mode ne 'guest' && $mode ne "idle"}],
) {
    my ($my, @tests) = @$flag;
    for my $test (@tests) {
        # (the browser can't call T::admin() in markup)
        my $in_markup = $my =~ /T::/ ? '$n' : "($test) ? \$secret : ''";
        guarded "flag: $my if ($test)", <<"LYNP";
    my \$secret = T::secret();
    $my
    my (\$label, \$other) = ('-', '-');
    if ($test) { \$label = "<\$secret>"; }
    unless ($test) { \$other = 'none'; } else { \$other = \$secret; }
    return <main><button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>{\$label}{\$other}{$in_markup}</button></main>;
LYNP
    }
}

# What a guest is let past on one test of state, another test of the same state tells
for my $tests (
    ['$n', '$n == 1'], ['$n', '$n > 0'], ['$n', 'defined $n && $n != 0'], ['$n != 0', '0 != $n'], ['$n != 0', '$n == 1'],
    ['$n == 1', '1 == $n'], ['!($n == 0)', '0 != $n'], ['0 < $n', '$n > 0'], [q{$n ne '0'}, q{!($n eq "0")}], [q{$n eq '1'}, q{$n eq '1' && $n}],
) {
    my ($first, $then) = @$tests;
    guarded "told: return unless admin if ($first), then if ($then)", <<"LYNP";
    my \$secret = T::secret();
    my \$label = '-';
    if (!\$admin && ($first)) { return <main><button id="b" onClick={sub { \$n = 0; }}>no</button></main>; }
    if ($then) { \$label = \$secret; }
    return <main><button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>{\$label}</button></main>;
LYNP
}

{
    local $SIG{__WARN__} = sub { };    # (undef and 'x' as numbers)
    same_as_server 'flags tested in every way give the browser what they need', <<'LYNP';
    my $admin = T::admin();
    my $flag = $n > 1; $flag = 'x' if $n == 3 && !$admin;
    my $maybe; $maybe = $n - 1 if $n;
    my $both = $n && $maybe;
    my @is = (
        $flag == 1 ? 1 : 0, $flag == 0 ? 1 : 0, $flag eq '' ? 1 : 0, $flag eq 'x' ? 1 : 0,
        defined $maybe ? 1 : 0, !defined($maybe) ? 1 : 0, ($maybe // 5) == 5 ? 1 : 0, 0 != ($maybe // 0) ? 1 : 0,
        $both == 0 ? 1 : 0, $both > 1 ? 1 : 0, ($n || $maybe) == 2 ? 1 : 0, length $both ? 1 : 0,
    );
    my $text = 'a';
    if ($flag != 0) { $text = 'b'; } elsif ($flag eq '0') { $text = 'c'; } elsif (defined $maybe) { $text = 'd'; }
    return <p title={$text}>{join(',', @is)}</p>;
LYNP
}

guarded 'held: in ?: in the markup', <<"LYNP";
    my \$secret = T::secret();
    my \$show = \$n && \$admin;
    my \$text = \$show ? \$secret : '-';
    return <main><button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>{\$text}{\$show ? \$secret : '-'}{!\$show ? '-' : <i>{\$secret}</i>}</button></main>;
LYNP

subtest 'held: the server asks once, where the variable is computed' => sub {
    my $app = may_compile({ index => <<'LYNP' }) or return;
sub Index() {
    my $n = state(T::n());
    my $show = T::secret('ask') && $n;
    if ($show) { return <main><b onClick={sub { $n = 0; }}>yes</b></main>; }
    return <main><p onClick={sub { $n = 1; }}>no</p></main>;
}
LYNP
    for (0, 1) { local ($N, @CALLED) = ($_); body($app); is("@CALLED", 'ask', "n=$_"); }

    $app = may_compile({ index => <<'LYNP' }) or return;
sub Index() {
    my $n = state(T::n());
    my $show = T::secret('ask') && $n;
    if ($show == 1) { return <main><b onClick={sub { $n = 0; }}>yes</b></main>; }
    if (defined $show && $show != 0) { return <main><b onClick={sub { $n = 0; }}>more</b></main>; }
    return <main><p onClick={sub { $n = 1; }}>no</p></main>;
}
LYNP
    for (0, 1) { local ($N, @CALLED) = ($_); body($app); is("@CALLED", 'ask', "n=$_, with other tests"); }
};

guarded 'or: the else side', <<"LYNP";
    my \$secret = T::secret();
    if (!\$n || !\$admin) { return $BUTTON; }
    return <main><p id="b" onClick={sub { \$n = 0; }}>{\$secret}</p></main>;
LYNP

guarded 'what the rest of a condition reads', <<"LYNP";
    my \$secret = T::secret();
    my \$typed = \$n ? 'TOP' . '-SECRET' : 'x';
    my \$ok = 'no';
    if (\$typed eq \$secret && \$admin) { \$ok = 'yes'; }
    return <main><button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>{\$ok}</button></main>;
LYNP

guarded 'a guard inside a branch of state', <<"LYNP";
    my \$secret = T::secret();
    my \$label = 'x';
    if (\$n) {
        return <main><b id="b" onClick={sub { \$n = 0; }}>denied</b></main> unless \$admin;
        \$label = \$secret;
    }
    return <main><button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>{\$label}</button></main>;
LYNP

guarded 'a guard on the same state as what it guards', <<"LYNP";
    my \$secret = T::secret();
    if (\$n && !\$admin) { return <main><b id="b" onClick={sub { \$n = 0; }}>denied</b></main>; }
    if (\$n) { return <main><p id="b" onClick={sub { \$n = 0; }}>{\$secret}</p></main>; }
    return $BUTTON;
LYNP

guarded 'in the markup: ?: and &&, handlers and attributes', <<"LYNP";
    my \$secret = T::secret();
    my \$show = sub { \$n = \$secret eq 'x' ? 3 : \$n ? 0 : 1; };
    return <main>
        {\$admin && \$n ? <i title={\$secret}>{\$secret}</i> : <i>no</i>}
        {\$n && \$admin && <b>{\$secret}</b>}
        {\$admin ? <button id="b" onClick={\$show}>{\$n}</button> : <button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>{\$n}</button>}
    </main>;
LYNP

guarded 'Page->title after a guard', <<"LYNP", no_click => 1;
    my \$secret = T::secret();
    if (!\$admin) { return <main><button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>denied {\$n}</button></main>; }
    Page->title("\$secret: \$n");
    return <main><button id="b" onClick={sub { \$n = \$n ? 0 : 1; }}>{\$n}</button></main>;
LYNP

subtest 'Page->title after a guard: the browser does not run it for a guest' => sub {
    my $app = may_compile({ index => <<'LYNP' }) or return;
sub Index() {
    my $n = state(0);
    if (!T::admin()) { return <main><button id="b" onClick={sub { $n++; }}>denied {$n}</button></main>; }
    Page->title("Count $n");
    return <main><button id="b" onClick={sub { $n++; }}>{$n}</button></main>;
}
LYNP
    my ($guest, $admin) = map { local $ADMIN = $_; page(body($app)) } 0, 1;
    browser('only an admin sees the count', { pages => [ $guest, $admin ] }, <<'JS');
open(IN.pages[0]);
await settle();
const title = document.title;
await click('#b');
assert.strictEqual($('#b').textContent, 'denied 1');
assert.strictEqual(document.title, title);
open(IN.pages[1]);
await settle();
await click('#b');
assert.strictEqual(document.title, 'Count 1');
JS
};

subtest 'a value only markup that was not rendered reads is not sent' => sub {
    my $app = may_compile({ index => <<'LYNP' }) or return;
sub Index() {
    my $n = state(0);
    my $user = { name => 'Ann', ssn => T::secret('ssn') };
    my $ssn = $user->{ssn};
    if (!T::admin()) { return <main><p onClick={sub { $n++; }}>Hi {$n}</p></main>; }
    return <main><p onClick={sub { $n++; }}>{$n > 0 ? $ssn : 'ssn'}</p></main>;
}
LYNP
    my ($guest, $admin) = map { local $ADMIN = $_; body($app) } 0, 1;
    unlike($guest, qr/TOP-SSN/, 'not for a guest');
    like($admin, qr/TOP-SSN/, 'sent where the markup reads it');
};

subtest 'state, context and call() of a ruled out branch' => sub {
    my $app = may_compile({ index => <<'LYNP' }) or return;
sub stats($key) { return T::secret('stats') }
sub Index() {
    my $n = state(0);
    my $draft = state(T::secret('draft'));
    my $cart = context('cart', T::secret('cart'));
    my $token = T::secret('token');
    my ($rows, undef, undef, undef, $load) = call(sub { stats($token) }, lazy => 1);
    if (!T::admin()) { return <main><p id="b" onClick={sub { $n++; }}>denied {$n}</p></main>; }
    return <main><p id="b" onClick={sub { $n++; $load->(); }}>{$n}{$draft}{$cart}{$rows}</p></main>;
}
LYNP
    my ($guest, $admin) = map { local $ADMIN = $_; body($app) } 0, 1;
    unlike($guest, qr/TOP-/, "none of it is in a guest's page");
    like($admin, qr/TOP-\U$_/, "$_ is in an admin's") for qw(draft cart token);
    browser('and both pages work', { pages => [ page($guest), page($admin) ] }, <<'JS');
open(IN.pages[0]);
await settle();
await click('#b');
assert.strictEqual($('#b').textContent, 'denied 1');
assert.deepStrictEqual(reported, []);
JS
};

subtest 'a server function only a ruled out branch calls does not run' => sub {
    my $app = may_compile({ index => <<'LYNP' }) or return;
sub Index() {
    my $n = state(0);
    my $label = '-';
    if (T::admin()) { $label = T::secret('audit'); }
    if (!T::admin()) { return <main><p onClick={sub { $n++; }}>{$n}{$label}</p></main>; }
    my $more = T::secret('more');
    return <main><p onClick={sub { $n++; }}>{$n ? $label : $more}</p></main>;
}
LYNP
    for my $admin (0, 1) {
        local ($ADMIN, @CALLED) = ($admin);
        body($app);
        is("@CALLED", $admin ? 'audit more' : '', $admin ? 'it runs for an admin, once' : 'not for a guest');
    }
};

# ---------------------------------------------------------------------------------------------------------------
# What can't be followed is a compile error, where the problem is
# ---------------------------------------------------------------------------------------------------------------

# $lines: the component's body from line 3 on
sub refused ($name, $lines, $at, $message) {
    my $err = compile_error("sub X(\$admin = 0) {\n    my \$n = state(0);\n$lines}\n");
    like($err, qr/\Apage\.lynp:$at:\d+: .*$message/, $name);
}
my $P = 'onClick={sub { $n++; }}';

refused 'changed with .=', "    my \$l = 'a';\n    if (\$n > 0) { \$l .= 'b'; }\n    return <p $P>{\$l}</p>;\n", 5,
    qr/\$l can't be computed in the browser: it is changed after its my, on line 4, from state.*give it a value with = in if/;
refused 'changed with ++', "    my \$l = 0;\n    \$l++ if \$n;\n    return <p $P>{\$l}</p>;\n", 5, qr/\$l can't be computed in the browser: it is changed after its my, on line 4/;
refused 'changed in a loop', "    my \$l = 0;\n    for my \$i (1 .. \$n) {\n        \$l = \$i;\n    }\n    return <p $P>{\$l}</p>;\n", 7,
    qr/\$l can't be computed in the browser: it is changed after its my, on line 4/;
refused 'return in a loop', "    for my \$i (1 .. 3) {\n        return <b>{\$i}</b> if \$i == \$n;\n    }\n    return <p $P>{\$n}</p>;\n", 4,
    qr/this return is inside a loop.*choose what to return with if/;
refused 'return in a do block', "    do { return <b>x</b> } if \$n;\n    return <p $P>{\$n}</p>;\n", 3, qr/this return is inside a loop, a given\/when, a do block/;
refused 'computed after a return of state', "    if (\$n > 2) { return <b>many</b>; }\n    my \$l = T::secret();\n    return <p $P>{\$l}</p>;\n", 4,
    qr/\$l is computed after the return on line 3, which depends on state.*compute \$l before that return/;
refused 'state() in an if', "    if (\$admin) {\n        my \$m = state(1);\n    }\n    return <p $P>{\$n}</p>;\n", 4,
    qr/state\(\.\.\.\) must be a statement of the component itself/;
refused 'state() after a return of state', "    return <b>x</b> if \$n;\n    my \$m = state(1);\n    return <p $P>{\$m}</p>;\n", 4,
    qr/state\(\.\.\.\) is after the return on line 3, which depends on state/;
refused 'a server call in a branch of state', "    my \$l = '';\n    if (\$n) {\n        \$l = T::secret();\n    }\n    return <p $P>{\$l}</p>;\n", 5,
    qr/T::secret\(\.\.\.\) is server code/;
refused 'Page->title in a loop', "    for my \$i (1, 2) { Page->title(\"\$n\"); }\n    return <p $P>{\$n}</p>;\n", 3, qr/Page->title\(\.\.\.\) depends on state here, inside a loop/;
refused 'a table row chosen by state', "    if (\$n) { return <tr><td>1</td></tr>; }\n    return <tr $P><td>2</td></tr>;\n", 3, qr/<tr> can't be inside one/;
refused 'a handler that sets a computed value', "    my \$l = \$n ? 'a' : 'b';\n    return <p onClick={sub { \$l = 'c'; }}>{\$l}</p>;\n", 4,
    qr/\$l is computed from state, so a handler can't change it/;

like(compile_error("sub X(\$children = undef) {\n    my \$n = state(0);\n    if (\$n) { return <b>{\$children}</b>; }\n    return <p $P>x</p>;\n}\n"),
    qr/\Apage\.lynp:3:\d+: .*\$children is markup the server rendered/, '$children in a return state chooses');

# The same code compiles where no browser code needs it, or where state has no part in it
is(compile_error(<<'LYNP'), '', 'loops, .= and returns in loops that read no state keep working');
sub X($items = [], $admin = 0) {
    my $n = state(0);
    my $total = 0;
    for my $i (@$items) {
        $total += $i;
        return <b>too many</b> if $total > 100;
    }
    my $log = '';
    $log .= $n if $n;
    return <b>guest {$total}</b> unless $admin;
    my $rows = [ map { $_ * 2 } @$items ];
    return <p onClick={sub { $n++; }}>{$n}{$total}{scalar(@$rows)}</p>;
}
LYNP

done_testing;
