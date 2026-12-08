# len

Count the characters of a string or the items of a list.

```sig
len [value?: any] (input?: any)
    -> int
```

The length of what it is given: for a string, its characters (not
its bytes); for bytes, the bytes; for a list, its items; for a table,
its rows; for a record, its fields.

## Arguments

| Argument | |
|---|---|
| `value` | The value, when it is not taken from the pipe. Give one or the other. |
| input | The value to measure, from the pipe. |

## Answers

An int.

## Examples

```msh
> "héllo" | len
5
> "héllo" | to-bytes | len
6
> [1, 2, 3] | len
3
> { a: 1, b: 2 } | len
2
> len "abc"
3
> [] | len
0
```

## Needs

Nothing. It is part of the language.

## See also

- [`first`](first.md)
- [`last`](last.md)
- [The msh language](../msh.md)
