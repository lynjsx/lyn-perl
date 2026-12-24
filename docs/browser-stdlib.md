# Perl Functions in the Browser (`__pe.pl`)

When interactive `.lynp` components call idiomatic Perl builtins inside reactive expressions or event handlers, Lyn Perl compiles them to tree-shaken helpers from `runtime/dist/perl.json` (`__pe.pl.*`).

**Pages only ship the exact Perl helpers they actually call**—plus their transitive internal dependencies (`toStr`, `toNum`, `isHash`, `truthy`).

## Supported Perl Builtins & Operators in the Browser

| Category | Supported Perl Functions & Idioms |
| --- | --- |
| **Strings** | `uc`, `lc`, `ucfirst`, `lcfirst`, `trim`, `chomp`, `length`, `substr`, `index`, `rindex`, `join`, `split`, `sprintf`, `.` concat, `.=` append, `"$var / $h->{k} / @{[ expr ]} / $#list / $1"` interpolation |
| **Regexes** | `$s =~ /re/` and `!~` (1 or `""`, and `$1`, `$2`, `$&` after a match), `m{re}i`, `qr//`, `$s =~ s/re/repl/g` as a statement, `(my $t = $s) =~ s/.../.../`, `s///r`, `s///e`, flags `i m s x g`; `\A`, `\z`, `\Z` and `$` as in Perl |
| **Statements** | `my $x`, `my @list`, `my %h`, `my ($a, $b) = ...`, `($a, $b) = ($b, $a)`, `for my $x (LIST) { }`, `foreach`, C-style `for (;;)`, `while`, `until`, `next`, `last`, statement modifiers (`... if`, `unless`, `for`, `while`, `until`), `return`, `die`, `$x++` (also on strings: `"az"++` is `"ba"`) |
| **Lists & Arrays** | `1 .. $n` and `'a' .. 'e'`, `push`/`unshift`/`pop`/`shift`, `$#{$arr}`, `qw(...)`, `map { ($_ => 1) } ...`, `map { ... } @{$arr}`, `grep { ... } @{$arr}`, `[ grep { ... } @{$arr} ]`, `scalar(@{$arr})`, `reverse`, `sort`, `sort { $a <=> $b } @{$arr}`, `push @{$arr}, $val`, `$arr->[-1]`, `$arr->[$i]`, `min`, `max`, `sum`, `sort_by($rows, $key, $dir)`, `slice($arr, $offset, $len)` |
| **Copies** | `[ @{$arr}, $new ]` and `[ @{$arr} ]` (array copies), `{ %{$h}, key => $v }` and `{ %{$h} }` (hash copies); edit a copy so the original stays unchanged until you assign it |
| **Hashes** | `$h->{key}`, `$h->{$dyn}`, `keys %$h`, `sort keys %$h`, `values %$h`, `exists($h->{key})`, `delete $h->{key}`, `{ k => $v }` literals, `"$k=$h->{$k}"` |
| **Numbers & Checks** | `int`, `abs`, `defined`, `ref`, `+ - * / % ** x`, `== != < > <= >= <=>`, `eq`/`ne`/`lt`/`gt`/`le`/`ge`/`cmp`, `.`, `.=`/`+=`/`-=`/`*=`/`/=`/`x=`, `\|\|`/`&&`/`//`, `and`/`or`/`not`/`!`, `if`/`elsif`/`else`/`unless`, `eval { ... }; if ($@) { ... }` |
| **Truthiness** | Exact Perl truthiness (`undef`, `""`, `0`, `"0"`, `false` are falsy; all other values are truthy!) |
| **Z-Index** | `z_index('modal', 0)`, `z_index_next('modal')`, `z_index_release('modal', $z)` |

## What Doesn't Compile

Browser code is the code of event handlers, of markup that reads state (text, attributes, `map`/`grep` blocks,
conditions) and of the subs those call. Perl the browser compiler has no translation for is a **compile error** at its
file and line, in `lynp check`, `lynp compile` and the dev server, never JavaScript that fails or does something else
in the browser:

```
ui/pages/report.lynp:14:1: error: in browser code, this declaration is not supported: local $n = 1
ui/pages/report.lynp:21:1: error: in browser code, triple() is a server function: it can't be called in a map, grep or sort block (call it in a for loop)
ui/pages/report.lynp:30:1: error: in browser code, $acc can't be computed in the browser: it is changed after its my, on line 28, from state; ...
```

Among them: `local`, `our`, `wantarray`, `each`, `splice`, `printf`, `open` and other I/O, `sleep`, `time`,
`localtime`, package functions (`Foo::bar()`), method calls on classes, bitwise operators, `<<`/`>>`, `tr///`,
`m//g` in scalar context, a variable inside a regex, labels, `redo`, `goto`, and functions that are neither a sub of the
app's `.lynp` files nor a builtin of the table above.

A handler may call the server functions of **other** `.lynp` files too (`ui/api/orders.lynp`): the call goes to the
server, as for one of the same file, and `lynp check` makes sure one of the app's files has it:

```
ui/pages/checkout.lynp:12:1: error: in browser code, wiz_review() is not defined: it is not a sub of this .lynp file, nor a server function of another one, nor a builtin of docs/browser-stdlib.md
```

A server function can't be called in markup the browser renders again (`<p>{total($n)}</p>` with `$n` state): the
browser can't wait for the server there. Call it in a handler and keep its answer in state, or use `call()`.

A local changed in place from state (in a loop, or with `.=`, `+=` or `++`) is an error where the browser reads it. One
assigned with `=` in `if`/`elsif`/`else` is fine (see [Conditions: `if`](components.md#conditions-if)):

```perl
my $items = state([1, 2, 3]);
my $acc = 0;
$acc += $_ for @{$items};   # the browser can't follow this
my $sum = sum(@{$items});   # this it recomputes when $items changes
```

A plain local (one that reads no state, such as `my $q = Page->query('q') // '';` or `my $label = 'Total';`) is sent
to the browser as it was when the page rendered, with the component's props, when browser code of the markup the server
rendered reads it: the browser gets that value and never runs the expression (so `Page->query`, database calls and the like stay on the server). `Page->title(...)` and
`Page->head(...)` with such a local are rendered on the server only: they don't make the page an island.

## Perl's Semantics in the Browser

Compiled browser code follows Perl, not JavaScript, wherever Perl's answer is defined. `t/20_parity.t` runs the same
code through Perl and, compiled, through the browser runtime in Node, and compares the results with each value's kind
(number, string, undef) kept.

- **Operators convert their operands as Perl does.** `==`, `!=`, `<`, `<=>` and the arithmetic operators read both
  sides as numbers (`"10" == 10.0` and `"abc" == 0` are true, `"3" + "4"` is 7, `"3 apples" * 2` is 6, `"0x10"` is 0);
  `eq`, `lt`, `cmp` and `.` read them as strings (`10 . 2` is `"102"`, `"10" lt "9"` is true, strings compare by code
  point). `%` takes the sign of its right side (`-7 % 3` is 2), `/` by zero dies as in Perl, `x` repeats a string.
- **A comparison gives `1` or `""`**, as Perl's do, so `{$a == $b}` renders `1` or nothing on both sides.
- **`||`, `&&`, `or`, `and` give one of their operands** and go by Perl's truthiness (`"0" || "d"` is `"d"`,
  `"0.0" || "d"` is `"0.0"`); `!` and `not` give `1` or `""`.
- **What is written into is what the arrow says**: `$list->{x} = 1`, `$hash->[0] = 1` and `delete $list->{x}` die with Perl's
  "Not a HASH reference" and "Not an ARRAY reference" (in `$@` after an `eval`). Reading `$list->{x}` gives `undef`. A hash
  inside a hash has to be there: `$h->{a} //= {}; $h->{a}{b} = 1`.
- **Two references are equal only when they are the same one** (`$e->{target} == $e->{currentTarget}`): a DOM
  element, an event or a hash is compared by identity, as Perl compares addresses. Only plain objects are hashes;
  other objects are passed through copies and spreads untouched.
- **Numbers are written as Perl writes them** (15 significant digits, half-way cases to even as C's printf):
  `0.1 + 0.2` is `0.3`, `1/3` is `0.333333333333333`, `1e-5` is `1e-05`, `100000000000000.5` is `100000000000000`,
  `9**9**9` is `Inf`. Text and attributes the browser renders use the same form, so hydration leaves the server's text
  as it is.
- **`sprintf`** takes Perl's formats: flags `-+ 0#`, width, `.precision`, `*`, `%N$`, and `%c %s %d %i %u %o %x %X %b
  %B %e %E %f %F %g %G %%`. Numbers are rounded from their exact value, half-way cases to even (`sprintf('%.0f', 2.5)`
  is `2`, `sprintf('%.2f', 0.125)` is `0.12`, `sprintf('%.2f', 2.675)` is `2.67`), as on the server. `%v` and `%a` are
  not supported (they are written as they are).
- **`split`** is Perl's: the pattern is a regex even when written as a string (`split('\|', 'x|y|z')` gives
  `x`, `y`, `z`), `' '` splits on whitespace and drops leading whitespace, captures are fields, trailing empty fields
  are dropped (unless the limit is negative), an empty string gives an empty list, and `split('', $s)` gives characters.
- **Strings are characters (code points)**, as on the server: `length('😀a')` is 2, and `substr`, `index`, `rindex`,
  `reverse`, `split('')` and regexes (compiled with JS's `u` flag) never cut an emoji in two. `ucfirst` gives the
  titlecase (`ucfirst('ǆungla')` is `ǅungla`, `ucfirst('ß')` is `Ss`), `lc` has no final-sigma rule, as Perl's.
- **`$x++` is Perl's**: undef gives 1, a string like `"az"`, `"Zz"` or `"a9"` gives `"ba"`, `"AAa"`, `"b0"`; `'a' ..
  'e'` and `'aa' .. 'ad'` are ranges too.
- **Text the browser sends is UTF-8**: a lone surrogate (half an emoji, cut by JS code of your own) is sent as U+FFFD.
- **A server function's answer is awaited before the statement reads state**: `$total = $total + rpc();` adds to the
  total as it is when the answer comes, so quick clicks all count.
- **Hash keys are strings**, as in Perl: `$h->{1}`, `$h->{"1"}` and `$h->{1.0}` are the same key, `$h->{0.1 + 0.2}`
  is `"0.3"` and `$h->{undef}` is `""`. A negative or computed index reads from the end or the integer part
  (`$a->[-1]`, `$a->[1.7]`).
- **`sort` without a block sorts by string** (code point order, as Perl's `sort`), and `sort { ... }` takes Perl's
  comparator (`<=>`, `cmp`, `or` between them).
- **`style={{ fontSize => '12px' }}`** renders as the server does: keys sorted, in kebab-case, `font-size: 12px`.
  Each key sets one property: a `;`, `{` or `}` in a value is escaped, so a value from data can't add others.

### Hash order

A Perl hash has no order: each server process lists `keys %$h` in its own order, so state sent as JSON comes in
whichever order the server's JSON encoder wrote it. The browser keeps that order (JS objects would put integer-like
keys such as `"10"` first), then adds new keys last; a deleted key added again goes last. What it sends back (RPC,
`live()`, hot reload) is written in that order. To show a hash in an order that is the same on the server and in the
browser, sort it: `sort keys %$h`.

### What still differs

- **Large and whole-number floats.** The browser has one number type: a whole number is written in full
  (`1000000000000000`) where the server writes a float that happens to be whole and from 1e15 on in exponent form
  (`2**53` is `9.00719925474099e+15` there). **Integers past ±(2^53 − 1)** keep their digits in the server's JSON
  (`9007199254740993` stays an integer, never a string), but the browser reads them as the nearest double
  (`9007199254740992`): send such ids as strings when the browser must keep them exact. Hydration keeps the text the
  server wrote, in a text binding (`{$id}`) and inside a block (a map, a condition, text around it) alike, until its
  value changes in the browser; then the browser writes the nearest double (`9.00719925474099e+15`).
- **A number used as a string.** Perl marks a number it has stringified (interpolated, compared with `eq`, sorted
  without a block) as a string too, and JSON::PP then sends it as `"10"`; in the browser it stays the number `10`. The
  value reads the same on both sides.
- **JSON booleans.** `true`/`false` from JSON are `JSON::PP::Boolean` on the server: they read as `"1"`/`"0"` in strings
  and render as nothing in text, which the browser matches. A comparison's result is `1`/`""` on both sides; newer Perls
  (5.36+) may send it to the browser as JSON `true`/`false`.
- **NaN and infinities** are numbers in the browser, as on the server, but JSON has no form for them: what the server
  sends (state, RPC answers, endpoints) has `null` in their place.

## Lyn List Helpers: `sort_by` and `slice`

Perl's `sort { ... }` block and array slices have no browser form, so Lyn adds two helpers that behave the same on the server and in the browser:

```perl
my $sorted = sort_by($rows, 'name', 'desc');   # new arrayref; numbers compare numerically, strings case-insensitively
my $page   = slice($sorted, ($cur - 1) * 20, 20);   # new arrayref, like JS/PHP array slice
```

The [UI kit's](ui-kit.md) `DataTable` uses both for its sorting and paging.

## Inspecting Emitted JS & Helper Tree-Shaking

```bash
lynp compile examples/taskboard/ui/pages/index.lynp --js
```

Or open **Lyn Studio → Diagnostics** (`/_lyn/studio`) to view per-file JS byte sizes, runtime modules, and exact `plHelpers` lists.

## Server-Only Code Never Leaks to the Browser

Any lowercase `sub` referencing `DBI`, a `Package::` name, `open`, `ENV`, `File::*`, `IO::*`, or a Lyn server facade (`Db`, `Cache`, `Queue`, `Schedule`, `Storage`, `Mail`, `Auth`, `Events`, `Service`, `Env`, `env`, `dispatch_job`, `job_progress`, `emit_event`, `live_notify`) stays strictly on the Perl server. Calling it from an event handler compiles to an auto-awaited `POST /_lyn/rpc` call.
