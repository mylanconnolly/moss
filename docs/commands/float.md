# float

Make a number with a fraction of a string or an int.

```sig
float [value?: string | int | float] (input?: string | int | float)
    -> ok float | err string
```

Reads a string as a number with a fraction, or converts an int.
The answer is a result, as for `int`.

## Arguments

| Argument | |
|---|---|
| `value` | A string, int or float, when it is not taken from the pipe. Give one or the other. |
| input | The same, from the pipe. |

## Answers

`ok` with the float, or `err` with a message when a string is not a number.

## Examples

```msh
> float 3
3.0
> float "2.5"
2.5
> (float 1)? / 2.0
0.5
> float "two"
err not a number: two
> float "1e-3"
0.001
```

## Needs

Nothing. It is part of the language.

## See also

- [`int`](int.md)
- [`round`](round.md)
- [The msh language](../msh.md)
