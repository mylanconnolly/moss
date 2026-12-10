# str

Write any value as a string.

```sig
str [value?: any] (input?: any)
    -> string
```

The string a value would be shown as on one line. It is the
conversion to use before joining a number to text with `+`, since
nothing converts by itself. An [exact number](../msh-values.md#exact-numbers) is
written as the calculator writes it, to 40 figures (`0.(3)`, or cut
and ending in `…`); [`exact-write`](exact-write.md) takes the figures.

## Arguments

| Argument | |
|---|---|
| `value` | The value, when it is not taken from the pipe. Give one or the other. |
| input | The value, from the pipe. |

## Answers

A string. It cannot fail.

## Examples

```msh
> str 42
42
> "there are " + (str 3)
there are 3
> str 2.50
2.5
> str [1, 2]
[1, 2]
> str { a: 1 }
{a: 1}
> 5 | str | type
string
```

## Needs

Nothing. It is part of the language.

## See also

- [`int`](int.md)
- [`float`](float.md)
- [`echo`](echo.md)
- [`to-data`](to-data.md)
- [The msh language](../msh.md)
