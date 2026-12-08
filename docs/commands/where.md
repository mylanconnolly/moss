# where

Keep the items for which a condition is true.

```sig
where CONDITION (input: list | table)
    -> list | table
```

`where` reads its condition once for every item of its input and
keeps the item when the condition is `true`. It is the one command
that takes an expression and not arguments, which is why it has no
signature for `signature` to show.

Inside the condition:

- A bare word that names a column of the current row is that column's
  value. This is what lets `where size > 1kb` read as it does.
- Any other bare word is a string, as everywhere else.
- `$it` is the whole item: use it for a list of plain values, or to
  reach a field whose name is not a simple word.

The condition must be a `bool`. Anything else is an error, not
"false".

## Arguments

| Argument | |
|---|---|
| `CONDITION` | An expression, read for each item. Everything after `where` up to the next `\|` is the condition. |

## Answers

The items that passed, in their order: a table for a table, a list
for a list. None passing is an empty one, not an error.

## Examples

```msh
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files | where size > 1kb
name     kind  size
-------  ----  ----
big.bin  file  8192
> $files | where kind == file and size < 100 | get name
notes.txt
> [3, 1, 2] | where $it > 1
3
2
> $files | where size > 1gb | len
0
> [1, 2] | where $it
error: where: condition is a int, not a bool
```

## Needs

Nothing. It is part of the language.

## See also

- [`filter`](filter.md) does the same with a function, for a condition that is kept in a variable or built elsewhere.
- [`find`](find.md) for the first match only; [`any`](any.md) and [`all`](all.md) for a yes or no.
- [Pipelines and verbs](../msh-pipelines.md#where).
