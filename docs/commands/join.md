# join

Make one string of a list of strings.

```sig
join [separator?: string] (input: [string])
    -> string
```

The items of a list, one after another, with the separator between
each pair. Every item must already be a string: a list of numbers is
refused, since nothing converts by itself. Use `map { str $it }`
first.

## Arguments

| Argument | |
|---|---|
| `separator` | What to put between items. Left out: nothing. |
| input | A list of strings. Required. |

## Answers

A string.

## Examples

```msh
> [a, b, c] | join ", "
a, b, c
> [a, b, c] | join
abc
> "a,b,c" | split "," | join " and "
a and b and c
> [1, 2, 3] | join ", "
error: join: input[0] is 1, not string
> [1, 2, 3] | map { str $it } | join ", "
1, 2, 3
```

## Needs

Nothing. It is part of the language.

## See also

- [`split`](split.md)
- [`echo`](echo.md)
- [`str`](str.md)
- [The msh language](../msh.md)
