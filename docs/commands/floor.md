# floor

Round a number down.

```sig
floor [value?: int | float] (input?: int | float)
    -> int | float
```

For a float, the whole number at or below it, still as a float: use `int` to make an int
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
> floor 2.5
2.0
> floor 2.4
2.0
> floor -2.5
-3.0
> floor 3
3
> (int (floor 2.6))?
2
> floor "2.5"
error: floor: value is "2.5", not int | float
```

## Needs

Nothing. It is part of the language.

## See also

- [`round`](round.md)
- [`ceil`](ceil.md)
- [`int`](int.md)
- [The msh language](../msh.md)
