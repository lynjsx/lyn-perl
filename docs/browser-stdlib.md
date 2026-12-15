# Perl Functions in the Browser (`__pe.pl`)

When interactive `.lynp` components call idiomatic Perl builtins inside reactive expressions or event handlers, Lyn Perl compiles them to tree-shaken helpers from `runtime/dist/perl.json` (`__pe.pl.*`).

**Pages only ship the exact Perl helpers they actually call**—plus their transitive internal dependencies (`toStr`, `toNum`, `isHash`, `truthy`).

## Supported Perl Builtins & Operators in the Browser

| Category | Supported Perl Functions & Idioms |
| --- | --- |
| **Strings** | `uc`, `lc`, `ucfirst`, `lcfirst`, `trim`, `chomp`, `length`, `substr`, `index`, `rindex`, `join`, `split`, `sprintf`, `.` concat, `.=` append, `"$var / $h->{k}"` interpolation |
| **Lists & Arrays** | `map { ... } @{$arr}`, `grep { ... } @{$arr}`, `[ grep { ... } @{$arr} ]`, `scalar(@{$arr})`, `reverse`, `sort`, `push @{$arr}, $val`, `min`, `max`, `sum` |
| **Hashes** | `$h->{key}`, `$h->{$dyn}`, `keys(%{$h})`, `values(%{$h})`, `exists($h->{key})`, `{ k => $v }` literals |
| **Numbers & Checks** | `int`, `abs`, `defined`, `ref`, `//` defined-or, `eq`/`ne`/`lt`/`gt`/`le`/`ge`, `and`/`or`/`not`, `if`/`elsif`/`else`/`unless`, `eval { ... }; if ($@) { ... }` |
| **Truthiness** | Exact Perl truthiness (`undef`, `""`, `0`, `"0"`, `false` are falsy; all other values are truthy!) |
| **Z-Index** | `z_index('modal', 0)`, `z_index_next('modal')`, `z_index_release('modal', $z)` |

## Inspecting Emitted JS & Helper Tree-Shaking

```bash
lynp compile examples/taskboard/ui/pages/index.lynp --js
```

Or open **Lyn Studio → Diagnostics** (`/_lyn/studio`) to view per-file JS byte sizes, runtime modules, and exact `plHelpers` lists.

## Server-Only Code Never Leaks to the Browser

Any lowercase `sub` referencing `DBI`, `Lyn::Db`, `open`, `ENV`, `File::*`, `IO::*`, `Lyn::Mail`, `Lyn::Storage`, or `Lyn::Queue` stays strictly on the Perl server. Calling it from an event handler compiles to an auto-awaited `POST /_lyn/rpc` call.
