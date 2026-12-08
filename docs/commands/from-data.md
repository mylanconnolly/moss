# from-data

Read a value from text in the language's own notation.

```sig
from-data [text?: string] (input?: string)
    -> any
```

The value a string describes: the reverse of `to-data`. It reads
literals and nothing else. It never runs a command, never looks up a
variable and never calls a function, so reading a file with it cannot
do anything. Every configuration file on the system is read this way.

A list of records that all have the same fields is answered as a
table.

## Arguments

| Argument | |
|---|---|
| `text` | The text, when it is not taken from the pipe. |
| input | The text, from the pipe. |

## Answers

The value. Text that is not data is an error.

## Examples

```msh
> "{ name: moss, port: 80 }" | from-data | get port
80
> "[1, 2, 3]" | from-data | len
3
> "[{ a: 1 }, { a: 2 }]" | from-data | type
table
> "{ n: (1 + 2) }" | from-data
error: data: literal expected (no commands, variables, or operators)
```

## Needs

Nothing. It is part of the language.

## See also

- [`to-data`](to-data.md)
- [`from-json`](from-json.md)
- [The msh language](../msh.md)
