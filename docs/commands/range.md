# range

The whole numbers from one up to, not including, another, or from one on without end.

```sig
range [from: int, to?: int]
    -> [int]
```

A list of ints starting at `from` and stopping before `to`. It is
how a pipeline is run a number of times, and how positions are
counted. When `to` is `from` the list is empty.

Without `to` the list has no end. No number is made until something
asks for it, so a pipeline takes what it wants: `range 0 | map { … }
| first 3` makes three. A list without end that is asked for whole
(shown at a prompt, bound with `let`) stops at the shell's bound on a
list with an error; see [`limits`](limits.md).

## Arguments

| Argument | |
|---|---|
| `from` | The first number. |
| `to` | Where to stop. This number is not in the list. Left out, there is no end. |

## Answers

A list of ints, made as they are asked for.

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
> range 1 | map { $it * $it } | take-while { $it < 30 }
1
4
9
16
25
> range 0 | find { $it * $it > 50 }
8
> range 3 0
error: range: from 3 to 0 is backwards
```

## Needs

Nothing. It is part of the language.

## See also

- [`map`](map.md)
- [`reduce`](reduce.md)
- [`first`](first.md), [`take-while`](take-while.md)
- [When the work is done](../msh-pipelines.md#when-the-work-is-done)
- [The msh language](../msh.md)
