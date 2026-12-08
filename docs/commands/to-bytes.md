# to-bytes

Turn a string into the bytes it is stored as.

```sig
to-bytes [value?: string | bytes] (input?: string | bytes)
    -> bytes
```

The bytes of a string in UTF-8. Bytes are their own type: they are
not text, cannot be joined to a string, and are shown only as a count.
Bytes given are answered unchanged.

## Arguments

| Argument | |
|---|---|
| `value` | A string or bytes, when it is not taken from the pipe. Give one or the other. |
| input | The same, from the pipe. |

## Answers

Bytes.

## Examples

```msh
> "héllo" | to-bytes
<bytes: 6>
> "héllo" | to-bytes | len
6
> "héllo" | len
5
> ("a" | to-bytes) + ("b" | to-bytes) | from-bytes
ab
> "a" + ("b" | to-bytes)
error: cannot add a string and a bytes
```

## Needs

Nothing. It is part of the language.

## See also

- [`from-bytes`](from-bytes.md)
- [`len`](len.md)
- [The msh language](../msh.md)
