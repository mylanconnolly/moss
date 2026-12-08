# reverse

The same items, last first.

```sig
reverse (input: list)
    -> list
```

A list or a table with its items in the opposite order. With
`sort-by` it gives the other direction of a sort, though `sort-by
COLUMN --desc` says that directly.

## Arguments

| Argument | |
|---|---|
| input | A list or a table. Required. |

## Answers

A list for a list, a table for a table.

## Examples

```msh
> [3, 1, 2] | reverse
2
1
3
> [] | reverse
> "abc" | reverse
error: reverse: input is abc, not list
```

## Needs

Nothing. It is part of the language.

## See also

- [`sort`](sort.md)
- [`sort-by`](sort-by.md)
- [`first`](first.md)
- [`last`](last.md)
- [The msh language](../msh.md)
