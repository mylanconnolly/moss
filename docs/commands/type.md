# type

Name the type of a value.

```sig
type [value?: any] (input?: any)
    -> string
```

The name of a value's type, as a string: one of `nothing`, `bool`,
`int`, `float`, `exact`, `string`, `bytes`, `list`, `record`, `table`,
`function`, `result`, `shape`, or for a handle the kind of thing it
stands for.

## Arguments

| Argument | |
|---|---|
| `value` | The value, when it is not taken from the pipe. Give one or the other. |
| input | The value, from the pipe. |

## Answers

A string.

## Examples

```msh
> type 1
int
> type 1.5
float
> type moss
string
> type [1, 2]
list
> type { a: 1 }
record
> type null
nothing
> type (ok 1)
result
> type (fn [x] { $x })
function
> [1, 2] | map { $it } | type
list
```

## Needs

Nothing. It is part of the language.

## See also

- [`check`](check.md)
- [`signature`](signature.md)
- [The msh language](../msh.md)
