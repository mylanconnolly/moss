# last

The last item of a list, or the last few.

```sig
last [count?: int] (input: list)
    -> any
```

Without a count, the last item itself, or nothing when the list is
empty. With a count, that many items from the end, as a list (or a
table, for a table), in their original order. Asking for more than
there are gives all of them.

## How much it holds

There is no knowing which item is last without going to the end, so
`last` goes through every item. It keeps only what it will answer:
one item, or the count asked for, however long the list.

```msh
> range 0 100000 | map { "line ${it}" } | last 2
line 99998
line 99999
```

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
> [10, 20, 30] | last
30
> [10, 20, 30] | last 2
20
30
> [10, 20, 30] | last 9
10
20
30
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files | last 1
name  kind  size
----  ----  ----
sub   dir   0
> ([] | last) == null
true
> ([10, 20, 30] | last) + 1
31
> [] | last 2 | len
0
> [10, 20] | last "one"
error: last: count is one, not int
```

## Needs

Nothing. It is part of the language.

## See also

- [`first`](first.md)
- [`reverse`](reverse.md)
- [`find`](find.md)
- [The msh language](../msh.md)
