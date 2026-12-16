# Perl Functions in the Browser (`__pe.pl`)

When interactive `.lynp` components call idiomatic Perl builtins inside reactive expressions or event handlers, Lyn Perl compiles them to tree-shaken helpers from `runtime/dist/perl.json` (`__pe.pl.*`).

**Pages only ship the exact Perl helpers they actually call**—plus their transitive internal dependencies (`toStr`, `toNum`, `isHash`, `truthy`).

## Supported Perl Builtins & Operators in the Browser

| Category | Supported Perl Functions & Idioms |
| --- | --- |
| **Strings** | `uc`, `lc`, `ucfirst`, `lcfirst`, `trim`, `chomp`, `length`, `substr`, `index`, `rindex`, `join`, `split`, `sprintf`, `.` concat, `.=` append, `"$var / $h->{k}"` interpolation |
| **Lists & Arrays** | `map { ... } @{$arr}`, `grep { ... } @{$arr}`, `[ grep { ... } @{$arr} ]`, `scalar(@{$arr})`, `reverse`, `sort`, `push @{$arr}, $val`, `min`, `max`, `sum`, `sort_by($rows, $key, $dir)`, `slice($arr, $offset, $len)` |
| **Copies** | `[ @{$arr}, $new ]` and `[ @{$arr} ]` (array copies), `{ %{$h}, key => $v }` and `{ %{$h} }` (hash copies); edit a copy so the original stays unchanged until you assign it |
| **Hashes** | `$h->{key}`, `$h->{$dyn}`, `keys(%{$h})`, `values(%{$h})`, `exists($h->{key})`, `{ k => $v }` literals |
| **Numbers & Checks** | `int`, `abs`, `defined`, `ref`, `//` defined-or, `eq`/`ne`/`lt`/`gt`/`le`/`ge`, `and`/`or`/`not`, `if`/`elsif`/`else`/`unless`, `eval { ... }; if ($@) { ... }` |
| **Truthiness** | Exact Perl truthiness (`undef`, `""`, `0`, `"0"`, `false` are falsy; all other values are truthy!) |
| **Z-Index** | `z_index('modal', 0)`, `z_index_next('modal')`, `z_index_release('modal', $z)` |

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
