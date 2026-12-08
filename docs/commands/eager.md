# eager

Has a list made now, all of it, and passes it on.

```sig
eager (input: list)
    -> list
```

A pipeline makes items as they are asked for, so `map { … } | first 5`
runs the function five times. `eager` between the two has every item
made first: the function runs for all of them, and then the next
stage takes what it wants.

It is for a stage whose work must all be done whatever comes after.
When the answers are not wanted at all, [`each`](each.md) says so
better.

## Arguments

| Argument | |
|---|---|
| input | A list or a table. Required. |

## Answers

The same items: a table when they are records of one shape, else a
list.

## Examples

```msh
> range 0 5 | map { $it * $it } | eager | first 2
0
1
> range 0 3 | eager | len
3
> "x" | eager
error: eager: input is x, not list
```

## Needs

Nothing. It is part of the language.

## See also

- [`each`](each.md)
- [`first`](first.md)
- [`limits`](limits.md)
- [When the work is done](../msh-pipelines.md#when-the-work-is-done)
