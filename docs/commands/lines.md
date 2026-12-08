# lines

Cut a string into its lines.

```sig
lines [text?: string] (input?: string)
    -> [string]
```

A list with one string for each line of the text. The line ends
themselves are not kept.

## Arguments

| Argument | |
|---|---|
| `text` | The text, when it is not taken from the pipe. |
| input | The text, from the pipe. |

## Answers

A list of strings.

## Examples

```msh
> "one\ntwo\nthree" | lines
one
two
three
> "one\ntwo" | lines | len
2
> lines "a\nb"
a
b
> "no line end" | lines
no line end
```

## Needs

Nothing. It is part of the language.

## See also

- [`split`](split.md)
- [`join`](join.md)
- [The msh language](../msh.md)
