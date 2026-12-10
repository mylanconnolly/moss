# float

Make a number with a fraction of a string or an int.

```sig
float [value?: string | int | float | exact] (input?: string | int | float | exact)
    -> ok float | err string
```

Reads a string as a number with a fraction, or converts an int. Of
an [exact number](../msh-values.md#exact-numbers) it is the float
nearest the value (a tie to the even one), worked out exactly; `err`
when the value is past the largest float, or too near half way between
two to tell which is nearer. The answer is a result, as for `int`.

## Arguments

| Argument | |
|---|---|
| `value` | A string, int, float or exact number, when it is not taken from the pipe. Give one or the other. |
| input | The same, from the pipe. |

## Answers

`ok` with the float, or `err` with a message when a string is not a number.

## Examples

```msh
> float 3
3.0
> float "2.5"
2.5
> float (exact "1/3")
0.3333333333333333
> float (exact "10^400")
err too large for a float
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
