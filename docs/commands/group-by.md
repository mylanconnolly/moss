# group-by

The rows that share a column's value, together.

```sig
group-by [column: string] (input: table)
    -> table
```

Answers a table with one row for each different value in `column`, in
the order each was first met. Each row has three columns: the value,
under the column's own name; `count`, how many rows had it; and
`rows`, those rows as a table.

So counting by a column is `group-by` and then `select`, and anything
else about each group (a total, the largest) is a `map` over the
groups that reads `rows`.

## How much it holds

Everything. The answer has every row in it, in the `rows` column, so
there is nothing `group-by` could let go of, and a table too large to
hold is too large to group. To count by a column over something that
large, keep the counts and not the rows, with
[`reduce`](reduce.md).

## Arguments

| Argument | |
|---|---|
| `column` | The column to group by. |
| input | A table. Required. |

## Answers

A table of `column`, `count` and `rows`. A column that is not there is
an error, and so is grouping by a column itself called `count` or
`rows`, which the answer's own would hide.

## Examples

```msh
> let files = [{ name: a.txt, kind: file, size: 1 }, { name: sub, kind: dir, size: 0 }, { name: b.txt, kind: file, size: 5 }]
> $files | group-by kind
kind  count  rows
----  -----  ---------------
file  2      <table: 2 rows>
dir   1      <table: 1 rows>
> $files | group-by kind | select kind count
kind  count
----  -----
file  2
dir   1
> ($files | group-by kind).0.rows
name   kind  size
-----  ----  ----
a.txt  file  1
b.txt  file  5
> $files | group-by kind | map { { kind: $it.kind, total: ($it.rows | get size | reduce 0 { $acc + $it }) } }
kind  total
----  -----
file  6
dir   0
> $files | group-by kind | where count > 1 | get kind
file
> $files | group-by nope
error: group-by: no column 'nope'
```

## Needs

Nothing. It is part of the language.

## See also

- [`uniq`](uniq.md)
- [`sort-by`](sort-by.md)
- [`where`](where.md)
- [Pipelines and verbs](../msh-pipelines.md#arranging)
