# round

Round a number to the nearest whole number.

```sig
round [value?: int | float] (input?: int | float)
    -> int | float
```

For a float, the nearest whole number, a half going away from zero, still as a float: use `int` to make an int
of it. An int is answered unchanged.

## Arguments

| Argument | |
|---|---|
| `value` | An int or a float, when it is not taken from the pipe. Give one or the other. |
| input | The same, from the pipe. |

## Answers

A float for a float, an int for an int.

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
error: round: value is "2.5", not int | float
```

## Needs

Nothing. It is part of the language.

## See also

- [`floor`](floor.md)
- [`ceil`](ceil.md)
- [`int`](int.md)
- [The msh language](../msh.md)
