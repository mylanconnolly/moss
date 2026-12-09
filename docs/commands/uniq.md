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

Each item is looked for among the ones kept, so a list with very many
different items is slow to go through this way.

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
