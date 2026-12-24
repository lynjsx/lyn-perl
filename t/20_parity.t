#!/usr/bin/env perl
# Server/browser parity: the same Perl code run by Perl and, compiled to JS (Lyn::Compiler::PerlToJs), by the browser
# runtime (runtime/dist/lyn.js + runtime/perl.js) in Node. Results are compared with each value's kind kept (a number,
# a string, undef, a JSON boolean): JSON would hide "10" vs 10.
#
# A Perl hash has no order (each process orders its keys differently), so hashes are compared by their sorted keys,
# as `sort keys %$h` lists them. What the browser must keep is the order the server's JSON gave and, after that, the
# order keys were added: the last part checks that against the JSON text and the code.
use v5.34;
use strict;
use warnings;
use feature "signatures";
no warnings "experimental::signatures";
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use JSON::PP ();
use B ();
use lib 'lib';
use Lyn::Compiler::Analyzer;
use Lyn::Compiler::PerlToJs;

plan skip_all => 'node not installed' unless `which node 2>/dev/null`;

my $JSON = JSON::PP->new->utf8(0)->allow_nonref(1);
my ($T, $F) = (JSON::PP::true, JSON::PP::false);
my $mixed = { b => 1, 10 => 2, 2 => 3, B => 4, a => 5 };

# [ name, Perl code (the browser subset), arguments ($x, $y, $h, $l, $t, $f; $u is undef) ]
my @CASES = (
    # --- numbers and strings: Perl converts each operand to what its operator wants
    [ 'num == on a numeric string',       '"10" == 10.0' ],
    [ 'num == on a non-numeric string',   '"abc" == 0' ],
    [ 'num == with spaces and exponent',  '[ " 12 " == 12, "1e3" == 1000, "10" == "10.0", "0x10" == 16 ]' ],
    [ 'eq compares strings',              '[ "10" eq 10.0, "1.0" eq 1, "1.0" == 1, 1 eq "1" ]' ],
    [ 'ne and != differ',                 '[ "1.0" ne "1", "1.0" != "1" ]' ],
    [ 'eq on variables',                  '$x eq $y', { x => 10, y => '10' } ],
    [ '== on variables',                  '$x == $y', { x => '1.50', y => 1.5 } ],
    [ '< compares numbers',               '[ "10" < "9", "10" lt "9", 10 > 9, "abc" lt "abd", "B" lt "a" ]' ],
    [ '<= >= le ge',                      '[ 2 <= "2.0", "2" le "2.0", "b" ge "a", 3 >= "4x" ]' ],
    [ '<=> and cmp',                      '[ $x <=> $y, $x cmp $y, 2 <=> 10, "2" cmp "10", "a" cmp "a" ]', { x => '9', y => 10 } ],
    [ '+ adds numeric strings',           '$x + $y', { x => '3', y => '4' } ],
    [ '. joins numbers as strings',       '$x . $y', { x => 1, y => 2 } ],
    [ '- * on strings',                   '[ "10" - "3", "3 apples" * 2, "abc" + 1, "1_000" + 0, ".5" + 0, "5." + 0 ]' ],
    [ '/ gives a float',                  '[ 10 / 4, 1 / 3, 2 / 2 ]' ],
    [ '% sign and integer parts',         '[ 10 % 3, -7 % 3, 7 % -3, 7.5 % 2, -7.5 % 2 ]' ],
    [ '** power',                         '[ 2 ** 10, 2 ** -1, -2 ** 2, 2 ** 0.5 ]' ],
    [ 'precedence',                       '[ 1 + 2 * 3, (1 + 2) * 3, 2 + 3 . 4, 10 - 2 - 3, 2 ** 3 ** 2 ]' ],
    [ 'float formatting',                 '[ 0.1 + 0.2, 1 / 7, 1e21, 1e-5, 0.0001, 1e100, 255 / 256, 1.0, 3.14e2, 1e15 + 0.5 ]' ],
    [ 'float in interpolation',           'my $v = 0.1 + 0.2; "v=$v"' ],
    [ 'float joined',                     'join(",", 0.1 + 0.2, 1 / 3, 2.50)' ],
    [ 'inf and nan',                      '[ "inf" + 0, "-inf" + 0, "nan" + 0, 9 ** 9 ** 9, -9 ** 9 ** 9 ]' ],
    [ 'x repeats',                        '[ "ab" x 3, "a" x 0, "a" x -1, $x x 2 ]', { x => 7 } ],
    [ 'unary minus on a string',          '[ -$x, -$y, -"5" ]', { x => 'foo', y => '-bar' } ],
    [ 'int and abs',                      '[ int("42.9abc"), int(-2.5), abs("-3"), int("abc") ]' ],
    [ 'undef in arithmetic and strings',  '[ $u + 1, "a" . $u, $u == 0, $u eq "" ]' ],
    [ '.= appends',                       '$x .= 1; $x', { x => 5 } ],
    [ '+= adds',                          '$x += "2"; $x', { x => '3' } ],
    [ '-= *= /= on strings',              '$x -= "1"; $y *= "3"; [ $x, $y ]', { x => '10', y => '2' } ],
    [ 'x= repeats',                       '$x x= 3; $x', { x => 'ab' } ],
    # --- truthiness and the logical operators, which give one of their operands
    [ '|| gives the operand',             '[ "0" || "d", "0.0" || "d", "" || 0, "00" || "d", 0 || $u ]' ],
    [ '&& gives the operand',             '[ "0" && "x", 1 && "x", "" && "x", $u && "x" ]' ],
    [ '// is defined-or',                 '[ $u // 5, 0 // 5, "" // 5 ]' ],
    [ 'or and and',                       '[ ("0" or "e"), ("a" and "b") ]' ],
    [ '! and not',                        '[ !1, !0, !"0", !"00", !"0.0", !"", !$u, not("x") ]' ],
    [ '! on a list',                      '[ !$l, !$h ]', { l => [], h => {} } ],
    [ 'ternary on a numeric string',      '$x == 1 ? "one" : "other"', { x => '1.0' } ],
    [ 'ternary on "0"',                   '$x ? "yes" : "no"', { x => '0' } ],
    [ 'if/elsif on coercions',            'my $r = "none"; if ($x eq "1") { $r = "eq" } elsif ($x == 1) { $r = "num" } $r', { x => '1.0' } ],
    [ 'unless and postfix if',            'my $r = 0; $r = 1 unless $x; $r = 2 if $x eq "0"; $r', { x => '0' } ],
    [ 'comparison results',               '[ 1 == 1, 1 == 2, "a" eq "a", "a" eq "b" ]' ],
    [ 'defined and exists',               '[ defined($x), defined($u), exists($h->{a}), exists($h->{z}) ]', { x => 0, h => { a => undef } } ],
    [ 'JSON booleans',                    '[ "$t", $f . "", $f ? 1 : 2, $t ? 1 : 2, $t + 1, $f == 0 ]', { t => $T, f => $F } ],
    # --- hashes (compared by their sorted keys) and lists
    [ 'sort keys: code point order',      '[ sort keys %$h ]', { h => $mixed } ],
    [ 'sort keys mapped',                 'join(",", map { "$_=$h->{$_}" } sort keys %$h)', { h => $mixed } ],
    [ 'scalar keys',                      'scalar(keys %$h)', { h => $mixed } ],
    [ 'values sum',                       'sum([ values %$h ])', { h => $mixed } ],
    [ 'a key set on an array dies',       'my $r = "set"; eval { $l->{x} = 3; }; $r = substr("$@", 0, 20) if $@; [ $r, $l ]', { l => [ 1, 2 ] } ],
    [ 'and deeper, and with an operator', 'my $n = 0; eval { $h->{l}{x} = 3; }; $n++ if $@; eval { $h->{l}{x}++; }; $n++ if $@; eval { $h->{l}{length} .= 3; }; $n++ if $@; [ $n, $h->{l} ]', { h => { l => [ 1, 2 ] } } ],
    [ 'a key deleted from an array dies', 'my $r = "gone"; eval { delete $l->{x}; }; $r = substr("$@", 0, 20) if $@; [ $r, $l ]', { l => [ 1, 2 ] } ],
    [ 'an index set on a hash dies',      'my $r = "set"; eval { $h->[0] = 3; }; $r = substr("$@", 0, 22) if $@; my $d = "gone"; eval { delete $h->[0]; }; $d = substr("$@", 0, 22) if $@; [ $r, $d, scalar(keys %$h) ]', { h => { a => 1 } } ],
    [ 'a key set on a text dies',         'my $r = "set"; eval { $x->{a} = 3; }; $r = substr("$@", 0, 30) if $@; [ $r, $x ]', { x => 'abc' } ],
    [ 'keys and indexes are set',         '$h->{l}[1] = 5; $h->{l}[-1] .= 6; $h->{m}{n} = 7; $l->[3] = 1; my %n; $n{a} = 1; my @m; $m[1] = 2; [ $h->{l}, $h->{m}{n}, scalar(@$l), $n{a}, $m[1] ]', { h => { l => [ 1, 2 ], m => {} }, l => [ 1 ] } ],
    [ 'operators without the arrow',      '$h->{l}[0] += "3"; $h->{l}[1] .= 4; $h->{m}{n} //= 7; $h->{m}{n} //= 8; $h->{q} //= 5; $h->{l}[2] ||= 6; $h->{m}{n}++; $h->{m}{t} = "ab"; $h->{m}{t} =~ s/a/b/; my $d = delete $h->{m}{t}; [ $h->{l}, $h->{m}{n}, $h->{q}, $d, scalar(keys %{$h->{m}}) ]', { h => { l => [ "1", 2 ], m => {} } } ],
    [ 'operators on my %n and my @m',     'my %n; $n{a} += "3"; $n{a} .= 4; $n{b} //= 2; $n{b}++; my @m = (1, 2); $m[0] += "2"; $m[-1] .= 5; my $d = delete $n{a}; [ $d, $n{b}, scalar(keys %n), $m[0], $m[1] ]' ],
    [ 'delete returns the value',         'my $v = delete $h->{10}; [ $v, sort keys %$h ]', { h => $mixed } ],
    [ 'delete with parens',               'my $v = delete($h->{$x}); [ $v, scalar(keys %$h) ]', { h => $mixed, x => 'b' } ],
    [ 'delete a missing key',             'my $v = delete $h->{zz}; [ $v, scalar(keys %$h) ]', { h => $mixed } ],
    [ 'computed keys are strings',        '$h->{0.1 + 0.2} = 1; $h->{1 + 1} = 2; $h->{$u} = 3; [ sort keys %$h ]', { h => {} } ],
    [ 'numeric-string keys',              '$h->{"01"} = "a"; $h->{1} = "b"; $h->{1.0} = "c"; $h', { h => {} } ],
    [ 'hash literal with integer keys',   'my $m = { b => 1, 10 => 2, 2 => 3 }; $m' ],
    [ 'hash literal with computed keys',  'my $m = { $x => 1, $y . "z" => 2 }; $m', { x => 'k', y => 3 } ],
    [ 'hash spread copies',               'my $c = { %$h, c => 3 }; $c->{a} = 9; [ $c, $h ]', { h => { a => 1, 10 => 2 } } ],
    [ 'exists with a computed key',       '[ exists($h->{$x}), exists($h->{$y}) ]', { h => { 1 => 0 }, x => 1, y => '1.0' } ],
    [ 'negative and computed index',      '[ $l->[-1], $l->[-2], $l->[$x], $l->[$y], $l->[9] ]', { l => [ 10, 20, 30 ], x => '1', y => 1.7 } ],
    [ 'write at a computed index',        '$l->[$x] = "w"; $l->[-1] = "z"; $l', { l => [ 1, 2, 3 ], x => '1' } ],
    [ 'numeric sort',                     '[ sort { $a <=> $b } @$l ]', { l => [ 10, 9, 2, '33', 1.5 ] } ],
    [ 'default sort is by string',        'join(",", sort @$l)', { l => [ 10, 9, 2, 'B', 'a', 'b', "\x{e9}", 'Z' ] } ],
    [ 'sort with or',                     '[ map { $_->{s} } sort { $a->{n} <=> $b->{n} or $a->{s} cmp $b->{s} } @$l ]',
        { l => [ { n => 2, s => 'b' }, { n => 1, s => 'z' }, { n => 2, s => 'a' } ] } ],
    [ 'reverse sort',                     '[ reverse sort { $a cmp $b } @$l ]', { l => [ 'b', 'a', 'c' ] } ],
    [ 'grep with a numeric test',         '[ grep { $_ > 2 } @$l ]', { l => [ '10', '3', 'abc', 1, '2.5' ] } ],
    [ 'map with arithmetic',              '[ map { $_ * 2 } @$l ]', { l => [ '10', '1.5', 'x' ] } ],
    [ 'arrays and hashes as operands',    '[ @$l == @$x, @$l != @$x, "n=" . @$l, @$l . "", %$h == 5, (@$l) == 3, @$l x 2, @$l <=> @$y, scalar(@$l) == @{$x} ]', { l => [ 1, 2, 3 ], x => [ 4, 5, 6 ], y => [ 1 ], h => $mixed } ],
    [ 'keys and grep as operands',        '[ keys(%$h) == keys(%$x), "n" . keys(%$h), (grep { $_ > 1 } @$l) == 2 ]', { l => [ 1, 2, 3 ], h => $mixed, x => { q => 1 } } ],
    [ 'an array before || and &&',        '[ @$l || 9, @$x || 9, (@$x && 1) + 0 ]', { l => [ 1, 2, 3 ], x => [] } ],
    [ '++ and -- on elements',            '$h->{new}++; $h->{new}++; $h->{down}--; $h->{s}++; $l->[1]++; [ $h->{new}, $h->{down}, $h->{s} + 0, $l->[0], $l->[1] + 0 ]', { h => { s => '5' }, l => [ 1, '2' ] } ],
    [ '++ as the last value',             '$h->{n}++', { h => { n => 4 } } ],
    [ 'one operator element in a list',   '[ [ @$l == 3 ], [ keys(%$h) > 1 ], [ @$l ], [ sort keys %$h ] ]', { l => [ 1, 2, 3 ], h => { b => 1, a => 2 } } ],
    [ 'scalar of a list in ==',           'scalar(@$l) == 3', { l => [ 1, 2, 3 ] } ],
    [ 'join floats',                      'join("-", @$l)', { l => [ 0.5, 2, '3.0' ] } ],
    [ 'min max sum',                      '[ min($l), max($l), sum($l) ]', { l => [ '10', '9', 2 ] } ],
    [ 'push',                             'push @$l, $x + 1; $l', { l => [ 1 ], x => '2' } ],
    [ 'length of a number',               '[ length(0.1 + 0.2), length(10 / 4) ]' ],
    [ 'sprintf',                          'sprintf("%s|%d|%.2f", 0.1 + 0.2, "42abc", "2.345")' ],
);

# --- Perl side ----------------------------------------------------------------------------------------------------
my $IS_BOOL = defined &builtin::is_bool;
sub pdump {
    my ($v) = @_;
    return 'undef' unless defined $v;
    if (ref $v eq 'ARRAY') { return '[' . join(',', map { pdump($_) } @$v) . ']'; }
    if (ref $v eq 'HASH')  { return '{' . join(',', map { "$_=>" . pdump($v->{$_}) } sort keys %$v) . '}'; }
    if (ref $v eq 'JSON::PP::Boolean') { return $v ? 'b:true' : 'b:false'; }
    my $f = B::svref_2object(\$v)->FLAGS;
    my ($pok, $iok, $nok) = map { $f & $_ ? 1 : 0 } B::SVp_POK(), B::SVp_IOK(), B::SVp_NOK();
    # A comparison's result (1 or ""): the browser has the number 1 and the string ""
    my $bool = $IS_BOOL ? builtin::is_bool($v) : ($pok && $iok && $nok && ($v eq '1' || $v eq ''));
    return $v ? 'n:1' : 's:' if $bool;
    return (($iok || $nok) && !$pok ? 'n:' : 's:') . "$v";
}

package Parity::Eval {
    use Lyn::Runtime::Helpers qw(sum min max);
    sub run {
        my ($code, $args) = @_;
        no warnings;
        my $sub = eval "sub { no warnings; my (\$x, \$y, \$h, \$l, \$t, \$f, \$u) = \@_; $code }" or die "$code: $@";
        return $sub->(@{$args}{qw(x y h l t f)}, undef);
    }
}

# --- browser side -------------------------------------------------------------------------------------------------
my @js_cases;
for my $c (@CASES) {
    my ($name, $code, $args) = @$c;
    my $p2j = Lyn::Compiler::PerlToJs->new(locals => { map { $_ => 1 } qw(x y h l t f u) });
    my $body = $p2j->emit_block_body($code, return_last => 1);
    push @js_cases, { name => $name, fn => "((\$x, \$y, \$h, \$l, \$t, \$f, \$u) => { $body })",
        args => $JSON->encode({ x => undef, y => undef, h => undef, l => undef, %{ $args // {} } }) };
}

# Order: what the browser keeps (a Perl hash has none to compare with): the JSON text's order, then the order added
my $ORDER_TEXT = '{"b":1,"10":2,"2":3,"a":{"z":1,"5":2,"\u0000x":3},"-1":4,"01":5,"4294967295":6}';
my @order_cases = (
    [ 'keys in the JSON text order',          '[ keys %$h ]',                                   [qw(b 10 2 a -1 01 4294967295)] ],
    [ 'nested keys in the JSON text order',   'my $n = $h->{a}; [ keys %$n ]',                  [ 'z', '5', "\x00x" ] ],
    [ 'values in the same order',             '[ map { ref($_) ? "h" : $_ } values %$h ]',      [qw(1 2 3 h 4 5 6)] ],
    [ 'keys added go last',                   '$h->{7} = 1; $h->{c} = 2; $h->{0} = 3; [ keys %$h ]', [qw(b 10 2 a -1 01 4294967295 7 c 0)] ],
    [ 'a key deleted and added again goes last', 'delete $h->{10}; $h->{10} = 9; [ keys %$h ]', [qw(b 2 a -1 01 4294967295 10)] ],
    [ 'a hash literal keeps its order',       'my $m = { b => 1, 10 => 2, 2 => 3 }; [ keys %$m ]', [qw(b 10 2)] ],
    [ 'a spread keeps the order',             'my $m = { %$h, 1 => "x" }; [ keys %$m ]',        [qw(b 10 2 a -1 01 4294967295 1)] ],
    [ 'a computed key keeps its place',       'my $m = { z => 1, $x => 2, 3 => 3 }; [ keys %$m ]', [qw(z 9 3)], { x => 9 } ],
);
for my $c (@order_cases) {
    my ($name, $code, $want, $args) = @$c;
    my $p2j = Lyn::Compiler::PerlToJs->new(locals => { map { $_ => 1 } qw(x h) });
    my $body = $p2j->emit_block_body($code, return_last => 1);
    push @js_cases, { name => $name, order => 1, fn => "((\$x, \$h) => { $body })",
        args => $JSON->encode({ x => $args ? $args->{x} : undef }) };
}

# References that aren't data (DOM elements, events, Dates, Sets: here instances of a class) are compared by identity
# and passed through untouched, as Perl compares two references by address; a "__proto__" key is a key
my %identity_code = (
    equality => '[ $x == $y, $x == $x, $x eq $y, $x eq $x, $x != $y, $x ne $x ]',
    hash_ops => 'my $d = delete $x->{a}; [ scalar(keys %$x), $d ]',
    spread   => 'my $m = { %$h, k => 1 }; $m',
    proto    => 'my $m = { __proto__ => 1, constructor => 2 }; [ $m->{__proto__}, $m->{constructor}, $m ]',
);
my %identity_js;
for my $k (sort keys %identity_code) {
    my $p2j = Lyn::Compiler::PerlToJs->new(locals => { map { $_ => 1 } qw(x y h) });
    $identity_js{$k} = '(($x, $y, $h) => { ' . $p2j->emit_block_body($identity_code{$k}, return_last => 1) . ' })';
}

my $harness = <<'JS';
const vm = require('vm');
const fs = require('fs');
const [dist, perlSrc, casesFile, orderText, identityFile] = process.argv.slice(2);
const sandbox = {
  console, URL, queueMicrotask, setTimeout: () => 0, clearTimeout: () => {},
  document: { readyState: 'complete', querySelector: () => null, querySelectorAll: () => [], addEventListener: () => {}, dispatchEvent: () => {} },
  location: { href: 'http://127.0.0.1/', origin: 'http://127.0.0.1' },
  history: { state: {}, pushState: () => {}, replaceState: () => {} },
  dispatchEvent: () => {}, CustomEvent: class { constructor(t, i) { this.type = t; this.detail = i && i.detail; } },
};
sandbox.window = sandbox; sandbox.globalThis = sandbox;
const ctx = vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(dist + '/lyn.js', 'utf8'), ctx);
const lyn = vm.runInContext(`(() => { const o = {}; __lyn.extend('parity', (c) => { Object.assign(o, c); return {}; }); return o; })()`, ctx);
vm.runInContext('__pe.pl = (' + fs.readFileSync(perlSrc, 'utf8').replace(/^\/\*[\s\S]*?\*\/\s*/, '').trim().replace(/;$/, '') + ')({ php: __pe.php, global: globalThis })', ctx);
const php = vm.runInContext('__pe.php', ctx);
const pl = vm.runInContext('__pe.pl', ctx);
// (the runtime before ordered hashes had none of these)
const parse = php.parseJson || JSON.parse;
const toJson = php.json || JSON.stringify;
const cmp = (a, b) => { const x = Array.from(a), y = Array.from(b); for (let i = 0; i < Math.min(x.length, y.length); i++) if (x[i] !== y[i]) return x[i].codePointAt(0) - y[i].codePointAt(0); return x.length - y.length; };
const dump = (v) => {
  if (v === null || v === undefined) return 'undef';
  if (Array.isArray(v)) return '[' + v.map(dump).join(',') + ']';
  if (typeof v === 'object') return '{' + Object.keys(v).sort(cmp).map((k) => k + '=>' + dump(v[k])).join(',') + '}';
  if (typeof v === 'boolean') return 'b:' + v;
  if (typeof v === 'number') return 'n:' + pl.str(v);
  return 's:' + v;
};
const out = [];
for (const c of JSON.parse(fs.readFileSync(casesFile, 'utf8'))) {
  try {
    const fn = vm.runInContext(c.fn, ctx);
    const a = parse(c.args);
    if (c.order) {
      // state from the server, through the island's reactive proxy as a handler sees it
      const target = vm.runInContext('({})', ctx); // (an object of the page's realm, as state is)
      target.h = parse(orderText);
      const state = lyn.reactive(target, () => {});
      const r = fn(a.x, state.h);
      out.push({ keys: Array.from(r, String), json: toJson(lyn.raw(state.h)) });
    } else {
      out.push({ dump: dump(fn(a.x, a.y, a.h, a.l, a.t, a.f, null)) });
    }
  } catch (err) {
    out.push({ dump: 'ERROR ' + err.message, keys: ['ERROR ' + err.message] });
  }
}
// JSON in and out keeps the text's order
const parsed = parse(orderText);
out.push({ roundtrip: toJson(parsed), copy: toJson(php.copy(parsed)) });
// References that aren't data
const id = {};
try {
  const fns = JSON.parse(fs.readFileSync(identityFile, 'utf8'));
  const [El, a, b] = vm.runInContext('(() => { class El {} ; return [El, new El(), new El()]; })()', ctx);
  a.a = 1;
  id.equality = vm.runInContext(fns.equality, ctx)(a, b);
  const r = vm.runInContext(fns.hash_ops, ctx)(a);
  id.hashOps = [r[0], r[1], a.a];
  const h = vm.runInContext('({})', ctx);
  h.el = b;
  h.set = vm.runInContext('new Set([1])', ctx);
  const m = vm.runInContext(fns.spread, ctx)(null, null, h);
  id.spread = [m.el === b, typeof m.set.has === 'function' && m.set.has(1), php.copy(b) === b, php.copy(h).el === b];
  const p = vm.runInContext(fns.proto, ctx)();
  id.proto = [p[0], p[1], Object.getPrototypeOf(p[2]) === vm.runInContext('Object.prototype', ctx), vm.runInContext('({}).constructor === Object', ctx)];
  // a style hash, as the server renders it
  const el = { attrs: {}, setAttribute(k, v) { this.attrs[k] = v; }, removeAttribute(k) { delete this.attrs[k]; } };
  lyn.applyAttr(el, 'style', vm.runInContext('({ zIndex: 3, color: "red", fontSize: 0.1 + 0.2, b10: 1, gone: null })', ctx));
  id.style = el.attrs.style;
} catch (err) {
  id.error = err.message;
}
out.push(id);
console.log(JSON.stringify(out));
JS

my $tmp = tempdir(CLEANUP => 1);
my $root = File::Spec->rel2abs('.');
open my $fh, '>:raw', "$tmp/h.js" or die $!;
print $fh $harness;
close $fh;
open $fh, '>:encoding(UTF-8)', "$tmp/cases.json" or die $!;
print $fh $JSON->encode(\@js_cases);
close $fh;
my $idfile = "$tmp/identity.json";
open $fh, '>:encoding(UTF-8)', $idfile or die $!;
print $fh $JSON->encode(\%identity_js);
close $fh;
my $raw = `node "$tmp/h.js" "$root/runtime/dist" "$root/runtime/perl.js" "$tmp/cases.json" '$ORDER_TEXT' "$idfile" 2>&1`;
my $results = eval { JSON::PP->new->utf8->decode($raw) } or BAIL_OUT("harness: $raw");

my $i = 0;
for my $c (@CASES) {
    my ($name, $code, $args) = @$c;
    # (the arguments as the server gets them from JSON, fresh for each case)
    my $want = pdump(Parity::Eval::run($code, $JSON->decode($js_cases[$i]{args})));
    is($results->[$i++]{dump}, $want, "parity: $name") or diag("  $code");
}

# The server's side of the order cases: decoding the text gives the same keys (in no order)
my $server = JSON::PP->new->decode($ORDER_TEXT);
is_deeply([ sort keys %$server ], [ sort qw(b 10 2 a -1 01 4294967295) ], 'the server decodes the same keys');
for my $c (@order_cases) {
    my ($name, $code, $want) = @$c;
    is_deeply($results->[$i++]{keys}, $want, "order: $name") or diag("  $code");
}
my $rt = $results->[$i];
is($rt->{roundtrip}, $ORDER_TEXT =~ s/\\u0000/\\u0000/r, 'order: JSON out has the keys in the order JSON in gave them');
is($rt->{copy}, $rt->{roundtrip}, 'order: a copy keeps the order');
is($results->[ scalar(@CASES) + 3 ]{json}, '{"b":1,"10":2,"2":3,"a":{"z":1,"5":2,"\u0000x":3},"-1":4,"01":5,"4294967295":6,"7":1,"c":2,"0":3}',
    'order: state written through the proxy goes back to the server in its order');

my $id = $results->[-1];
is($id->{error}, undef, 'identity: no error');
is_deeply($id->{equality}, [ '', 1, '', 1, 1, '' ], 'identity: two objects that are not data are equal only when they are the same one (==, eq, !=, ne)');
is_deeply($id->{hashOps}, [ 0, undef, 1 ], 'identity: keys and delete leave an object that is not a hash alone');
is_deeply($id->{spread}, [ JSON::PP::true, JSON::PP::true, JSON::PP::true, JSON::PP::true ], 'identity: copies and spreads pass objects through, a Set keeps its methods');
is_deeply($id->{proto}, [ 1, 2, JSON::PP::true, JSON::PP::true ], 'identity: a "__proto__" key in a hash literal is a key, never the prototype');

require Lyn::Runtime::Helpers;
my $server_style = Lyn::Runtime::Helpers::_lyn_render_attr('style', { zIndex => 3, color => 'red', fontSize => 0.1 + 0.2, b10 => 1, gone => undef });
is(qq{ style="$id->{style}"}, $server_style, 'style: a style hash renders as the server renders it (sorted keys, kebab-case)');

# `$h->{tick()} += 1` reads the element and writes it, but calls tick() once, as Perl does
for my $st ('$h->{tick()} += 1', '$h->{tick()} .= "x"', '$h->{tick()} ||= 3', '$l->[tick()] *= 4', '$h->{tick()}++', '$h->{a}->{tick()}--') {
    my $js = Lyn::Compiler::PerlToJs->new(browser_fns => { tick => 1 }, locals => { h => 1, l => 1 })->emit_block_body("$st;");
    is(() = $js =~ /\btick\b\S*?\(/g, 1, "a subscript is evaluated once: $st") or diag $js;
}

done_testing();
