# map

Make a new list by doing something to every item.

```sig
map [f: function] (input: list)
    -> list
```

Calls a function once for each item of its input and answers a
list of what the function answered, in the same order. A block in
braces is the short way to write the function: inside it `$it` is the
item. A function kept in a variable works too.

When every answer is a record with the same fields, the result is a
table.

## Arguments

| Argument | |
|---|---|
| `f` | A function of one argument, or a block that uses `$it`. |
| input | A list or a table. For a table, each item is a row, as a record. Required. |

## Answers

A list as long as the input, or a table.

## Examples

```msh
> [1, 2, 3] | map { $it * 10 }
10
20
30
> let inc = fn [x] { $x + 1 }
> [1, 2, 3] | map $inc
2
3
4
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files | map { $it.name }
notes.txt
big.bin
sub
> $files | map { { name: $it.name, big: ($it.size > 1kb) } }
name       big
---------  -----
notes.txt  false
big.bin    true
sub        false
> [1, 2] | map 3
error: map: f is 3, not function
```

## Needs

Nothing. It is part of the language.

## See also

- [`filter`](filter.md)
- [`reduce`](reduce.md)
- [`where`](where.md)
- [The msh language](../msh.md)
