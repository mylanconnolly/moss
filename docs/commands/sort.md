# sort

A list's items in order, smallest first.

```sig
sort [...: "--desc"] (input: list)
    -> list
```

Numbers sort as numbers, ints and floats together, and strings byte by
byte, so capitals come before small letters. `--desc` gives the largest
first. Items that are equal keep the order they came in.

It sorts a plain list. A table's rows have no order of their own, so a
table is sorted by one of its columns with [`sort-by`](sort-by.md).

## Arguments

| Argument | |
|---|---|
| input | A list of numbers or of strings. Required. |
| `--desc` | Largest first. |

## Answers

A list. A list that mixes kinds with no order between them (a number
and a word), a list of records, and a table are errors that say which.

## Examples

```msh
> [3, 1, 2] | sort
1
2
3
> [pear, apple, fig] | sort --desc
pear
fig
apple
> [2, 1.5, 1] | sort
1
1.5
2
> [1, two] | sort
error: sort: the list holds a int and a string, which have no order
> [{ n: 2 }, { n: 1 }] | sort
error: sort: records have no order of their own; sort-by COLUMN sorts them by a field
> [3, 1, 2, 1] | sort | uniq
1
2
3
> "the quick brown fox" | split | sort | first
brown
```

## Needs

Nothing. It is part of the language.

## See also

- [`sort-by`](sort-by.md)
- [`uniq`](uniq.md)
- [`reverse`](reverse.md)
- [Pipelines and verbs](../msh-pipelines.md#arranging)
