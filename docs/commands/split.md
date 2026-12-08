# split

Cut a string at each separator.

```sig
split [separator?: string] (input: string)
    -> [string]
```

A list of the pieces of a string between each occurrence of the
separator. With no separator the string is cut at spaces.

## Arguments

| Argument | |
|---|---|
| `separator` | What to cut at. Left out: a space. |
| input | The string. Required. |

## Answers

A list of strings.

## Examples

```msh
> "one two three" | split
one
two
three
> "a,b,c" | split ","
a
b
c
> "2026-12-08" | split "-" | first
2026
> "a,b" | split "," | len
2
> 5 | split
error: split: input is 5, not string
```

## Needs

Nothing. It is part of the language.

## See also

- [`join`](join.md)
- [`lines`](lines.md)
- [The msh language](../msh.md)
