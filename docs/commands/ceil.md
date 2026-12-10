# ceil

Round a number up.

```sig
ceil [value?: int | float | exact] (input?: int | float | exact)
    -> int | float | exact
```

For a float, the whole number at or above it, still as a float: use `int` to make an int
of it. An [exact number](../msh-values.md#exact-numbers) gives the whole number at or above it, as an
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
> ceil 2.5
3.0
> ceil 2.4
3.0
> ceil -2.5
-2.0
> ceil 3
3
> (int (ceil 2.6))?
3
> ceil "2.5"
error: ceil: value is "2.5", not int | float | exact
> ceil (exact-sqrt 2)
2
```

## Needs

Nothing. It is part of the language.

## See also

- [`round`](round.md)
- [`floor`](floor.md)
- [`int`](int.md)
- [The msh language](../msh.md)
