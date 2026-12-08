# first

The first item of a list, or the first few.

```sig
first [count?: int] (input: list)
    -> any
```

Without a count, the first item itself, or nothing when the list is
empty. With a count, that many items from the start, as a list (or a
table, for a table), in their original order. Asking for more than
there are gives all of them.

## Arguments

| Argument | |
|---|---|
| `count` | How many. Left out, the answer is the one item and not a list. |
| input | A list or a table. Required. |

## Answers

With no count: the item, or nothing. Test for an empty list with
`== null` or a `match`. With a count: a list of up to `count` items,
empty when there are none.

## Examples

```msh
> [10, 20, 30] | first
10
> [10, 20, 30] | first 2
10
20
> [10, 20, 30] | first 9
10
20
30
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files | first 1
name       kind  size
---------  ----  ----
notes.txt  file  27
> ([] | first) == null
true
> ([10, 20, 30] | first) + 1
11
> [] | first 2 | len
0
> [10, 20] | first "one"
error: first: count is one, not int
```

## Needs

Nothing. It is part of the language.

## See also

- [`last`](last.md)
- [`reverse`](reverse.md)
- [`find`](find.md)
- [The msh language](../msh.md)
