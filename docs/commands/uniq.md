# uniq

Each item once.

```sig
uniq (input: list)
    -> list
```

Keeps the first of every item that appears more than once and drops
the rest, leaving the order as it was. The list does not have to be
sorted first. Two items are the same when `==` says so: a list or a
record is compared piece by piece, and `1` and `1.0` are one number.

On a table it drops rows that repeat an earlier row in every column.

## How much it holds

`uniq` gives each new item as it is met, so a pipeline can stop it
early, and it never holds the list it is given. It does hold one of
each different item, to know what it has met: memory goes with how
many different items there are, not with how many items.

```msh
> range 0 | map { $it % 5 } | uniq | first 3
0
1
2
```

An item is found among the ones kept by what it holds, so very many
different items cost no more each than a few. What is kept is in the
line's own memory (2 MB at a shell, 1 MB in a script), so that is
what bounds how many different items there can be: tens of thousands
of short ones. It is given back when the pipeline is done, and a
loop that asks for `uniq` each turn uses the same memory each time.

Two items are the same when they hold the same: a number is the same
as another of the same worth (`1` and `1.0`), in an item and in the
fields of a row; a record is the same whatever order its fields are
in; a list must match item for item.

```msh
> [1, 1.0, 2, "1", 2.0] | uniq
1
2
1
> [{ a: 1, b: x }, { b: x, a: 1.0 }] | uniq | len
1
```

## Arguments

| Argument | |
|---|---|
| input | A list or a table. Required. |

## Answers

A list for a list, a table for a table.

## Examples

```msh
> [1, 2, 1, 3, 2] | uniq
1
2
3
> [b, a, b] | uniq
b
a
> [[1, 2], [1, 2], [3]] | uniq | len
2
> [{ kind: file }, { kind: dir }, { kind: file }] | uniq
kind
----
file
dir
> [{ name: a, kind: file }, { name: b, kind: file }] | get kind | uniq
file
> [] | uniq | len
0
```

## Needs

Nothing. It is part of the language.

## See also

- [`sort`](sort.md)
- [`group-by`](group-by.md)
- [Pipelines and verbs](../msh-pipelines.md#arranging)
