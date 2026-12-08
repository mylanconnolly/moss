# filter

Keep the items for which a function is true.

```sig
filter [f: function] (input: list)
    -> list
```

Calls a function for each item and keeps the items for which it
answered `true`. It is `where` with a function in place of a written
condition, for when the test is kept in a variable or made elsewhere.

The function must answer a `bool`.

## Arguments

| Argument | |
|---|---|
| `f` | A function of one argument, or a block that uses `$it`. |
| input | A list or a table. Required. |

## Answers

The items that passed, in their order.

## Examples

```msh
> range 0 6 | filter { $it % 2 == 0 }
0
2
4
> let big = fn [f] { $f.size > 1kb }
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files | filter $big | get name
big.bin
> [1, 2] | filter { $it }
error: filter: condition is a int, not a bool
```

## Needs

Nothing. It is part of the language.

## See also

- [`where`](where.md)
- [`find`](find.md)
- [`any`](any.md)
- [`all`](all.md)
- [The msh language](../msh.md)
