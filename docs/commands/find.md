# find

The first item for which a function is true.

```sig
find [f: function] (input: list)
    -> any
```

Calls a function for each item in order and answers the first item
for which it was `true`, without looking at the rest. When there is
none the answer is nothing, which a `match` or `== null` can test.

## Arguments

| Argument | |
|---|---|
| `f` | A function of one argument, or a block that uses `$it`. It must answer a `bool`. |
| input | A list or a table. Required. |

## Answers

The item, or nothing.

## Examples

```msh
> [1, 2, 3] | find { $it > 1 }
2
> ([1, 2, 3] | find { $it > 5 }) == null
true
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files | find { $it.kind == dir }
name: sub
kind: dir
size: 0
> match ($files | find { $it.size > 1gb }) { nothing => "none that big"; $f => $f.name }
none that big
```

## Needs

Nothing. It is part of the language.

## See also

- [`filter`](filter.md)
- [`where`](where.md)
- [`any`](any.md)
- [The msh language](../msh.md)
