# range

The whole numbers from one up to, not including, another.

```sig
range [from: int, to: int]
    -> [int]
```

A list of ints starting at `from` and stopping before `to`. It is
how a pipeline is run a number of times, and how positions are
counted. When `to` is not above `from` the list is empty.

## Arguments

| Argument | |
|---|---|
| `from` | The first number. |
| `to` | Where to stop. This number is not in the list. |

## Answers

A list of ints.

## Examples

```msh
> range 0 4
0
1
2
3
> range 3 5
3
4
> range 5 5 | len
0
> range 0 5 | map { $it * $it }
0
1
4
9
16
> range 1 5 | reduce 0 { $acc + $it }
10
> range 1
error: range: to expected
```

## Needs

Nothing. It is part of the language.

## See also

- [`map`](map.md)
- [`reduce`](reduce.md)
- [The msh language](../msh.md)
