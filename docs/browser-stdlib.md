# Perl Functions in the Browser (`__pe.pl`)

When interactive `.lynp` components call idiomatic Perl builtins inside reactive expressions or event handlers, Lyn Perl compiles them to tree-shaken helpers from `runtime/dist/perl.json` (`__pe.pl.*`).

**Pages only ship the exact Perl helpers they actually call**—plus their transitive internal dependencies (`toStr`, `toNum`, `isHash`, `truthy`).

## Supported Perl Builtins & Operators in the Browser

| Category | Supported Perl Functions & Idioms |
| --- | --- |
| **Strings** | `uc`, `lc`, `ucfirst`, `lcfirst`, `trim`, `chomp`, `length`, `substr`, `index`, `rindex`, `join`, `split`, `sprintf`, `.` concat, `.=` append, `"$var / $h->{k}"` interpolation |
| **Lists & Arrays** | `map { ... } @{$arr}`, `grep { ... } @{$arr}`, `[ grep { ... } @{$arr} ]`, `scalar(@{$arr})`, `reverse`, `sort`, `sort { $a <=> $b } @{$arr}`, `push @{$arr}, $val`, `$arr->[-1]`, `$arr->[$i]`, `min`, `max`, `sum`, `sort_by($rows, $key, $dir)`, `slice($arr, $offset, $len)` |
| **Copies** | `[ @{$arr}, $new ]` and `[ @{$arr} ]` (array copies), `{ %{$h}, key => $v }` and `{ %{$h} }` (hash copies); edit a copy so the original stays unchanged until you assign it |
| **Hashes** | `$h->{key}`, `$h->{$dyn}`, `keys %$h`, `sort keys %$h`, `values %$h`, `exists($h->{key})`, `delete $h->{key}`, `{ k => $v }` literals, `"$k=$h->{$k}"` |
| **Numbers & Checks** | `int`, `abs`, `defined`, `ref`, `+ - * / % ** x`, `== != < > <= >= <=>`, `eq`/`ne`/`lt`/`gt`/`le`/`ge`/`cmp`, `.`, `.=`/`+=`/`-=`/`*=`/`/=`/`x=`, `\|\|`/`&&`/`//`, `and`/`or`/`not`/`!`, `if`/`elsif`/`else`/`unless`, `eval { ... }; if ($@) { ... }` |
| **Truthiness** | Exact Perl truthiness (`undef`, `""`, `0`, `"0"`, `false` are falsy; all other values are truthy!) |
| **Z-Index** | `z_index('modal', 0)`, `z_index_next('modal')`, `z_index_release('modal', $z)` |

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
- **Two references are equal only when they are the same one** (`$e->{target} == $e->{currentTarget}`): a DOM
  element, an event or a hash is compared by identity, as Perl compares addresses. Only plain objects are hashes;
  other objects are passed through copies and spreads untouched.
- **Numbers are written as Perl writes them** (15 significant digits): `0.1 + 0.2` is `0.3`, `1/3` is
  `0.333333333333333`, `1e-5` is `1e-05`, `9**9**9` is `Inf`. Text and attributes the browser renders use the same form.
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
  (`2**53` is `9.00719925474099e+15` there). Integers past 2^53 lose precision in the browser.
- **A number used as a string.** Perl marks a number it has stringified (interpolated, compared with `eq`, sorted
  without a block) as a string too, and JSON::PP then sends it as `"10"`; in the browser it stays the number `10`. The
  value reads the same on both sides.
- **JSON booleans.** `true`/`false` from JSON are `JSON::PP::Boolean` on the server: they read as `"1"`/`"0"` in strings
  and render as nothing in text, which the browser matches. A comparison's result is `1`/`""` on both sides; newer Perls
  (5.36+) may send it to the browser as JSON `true`/`false`.
- **String lengths** count UTF-16 units in the browser (`length`, `substr`, `index`), characters on the server: they
  differ only for characters outside the Basic Multilingual Plane (emoji).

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
