# to-data

Write a value as text in the language's own notation.

```sig
to-data [value?: any] (input?: any)
    -> string
```

A string that `from-data` reads back into the same value: numbers,
strings, bools, `null`, lists and records, written as you would write
them in a script. A table is written as a list of records. It is the
way to keep a value in a file.

Functions, results, handles, shapes and bytes are not data and are
refused.

## Arguments

| Argument | |
|---|---|
| `value` | The value, when it is not taken from the pipe. Give one or the other. |
| input | The value, from the pipe. |

## Answers

A string on one line.

## Examples

```msh
> { name: moss, tags: [a, b], port: 80 } | to-data
{name: moss, tags: [a, b], port: 80}
> [1, "two words", true, null] | to-data
[1, "two words", true, null]
> { name: moss } | to-data | from-data | get name
moss
> (ok 1) | to-data
error: to-data: a result is not data (functions, results, handles and bytes never are)
```

## Needs

Nothing. It is part of the language.

## See also

- [`from-data`](from-data.md)
- [`to-json`](to-json.md)
- [The msh language](../msh.md)
