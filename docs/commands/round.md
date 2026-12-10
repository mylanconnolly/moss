# round

Round a number to the nearest whole number.

```sig
round [value?: int | float | exact] (input?: int | float | exact)
    -> int | float | exact
```

For a float, the nearest whole number, a half going away from zero, still as a float: use `int` to make an int
of it. An [exact number](../msh-values.md#exact-numbers) gives the nearest whole number, a half going away from zero, as an
exact number, decided exactly; one that is on the edge and is not seen
to be (an expression that is a whole number, or for `round` a half,
without being found to be) is refused rather than guessed. An int is answered unchanged.

## Arguments

| Argument | |
|---|---|
| `value` | An int, a float or an exact number, when it is not taken from the pipe. Give one or the other. |
| input | The same, from the pipe. |

## Answers

A float for a float, an int for an int, an exact number for an exact number.

## Examples

```msh
> round 2.5
3.0
> round 2.4
2.0
> round -2.5
-3.0
> round 3
3
> (int (round 2.6))?
3
> round "2.5"
error: round: value is "2.5", not int | float | exact
> round (exact "5/2")
3
```

## Needs

Nothing. It is part of the language.

## See also

- [`floor`](floor.md)
- [`ceil`](ceil.md)
- [`int`](int.md)
- [The msh language](../msh.md)
