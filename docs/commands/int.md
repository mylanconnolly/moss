# int

Make a whole number of a string or a float.

```sig
int [value?: string | int | float | exact] (input?: string | int | float | exact)
    -> ok int | err string
```

Reads a string as a whole number, or drops the fraction of a
float. An [exact number](../msh-values.md#exact-numbers) that is a
whole number is its int; one that is not is an `err`, as a string with
a fraction is (`round`, `floor` or `ceil` first say which whole number
to take). Because a string may not be a number, the answer is a result:
handle the `err`, or use `?` to say that a bad number is a failure.

Only digits are read. A size suffix is part of the language's own
numbers, not of a string: `int "4kb"` is an `err`.

## Arguments

| Argument | |
|---|---|
| `value` | A string, int, float or exact number, when it is not taken from the pipe. Give one or the other. |
| input | The same, from the pipe. |

## Answers

`ok` with the int. `err` with a message when a string is not a
number, or a float is too large to be an int.

## Examples

```msh
> int "42"
42
> (int "42")? + 1
43
> int "forty-two"
err not a number: forty-two
> match (int "x") { ok $n => $n; err _ => 0 }
0
> int 2.9
2
> int "4kb"
err not a number: 4kb
> "7" | int
7
> int (exact "12/4")
3
> int (exact "5/2")
err not a whole number: 2.5
```

## Needs

Nothing. It is part of the language.

## See also

- [`float`](float.md)
- [`str`](str.md)
- [`round`](round.md)
- [The msh language](../msh.md)
