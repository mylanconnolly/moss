# to-bytes

Turn a string, or a list of ints, into bytes.

```sig
to-bytes [value?: string | bytes | [int]] (input?: string | bytes | [int])
    -> bytes
```

The bytes of a string in UTF-8. Bytes are their own type: they are
not text, cannot be joined to a string, and are shown only as a count.
Bytes given are answered unchanged.

A list of ints is the bytes with those values, each 0 to 255: how a
message for a device is put together. [`to-ints`](to-ints.md) is the
other way.

## Arguments

| Argument | |
|---|---|
| `value` | A string, bytes, or a list of ints, when it is not taken from the pipe. Give one or the other. |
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
> [0x68, 0x69] | to-bytes | from-bytes
hi
> [0x7e, 300] | to-bytes
error: to-bytes: item 1 is 300; a byte is 0 to 255
```

## Needs

Nothing. It is part of the language.

## See also

- [`from-bytes`](from-bytes.md)
- [`len`](len.md)
- [The msh language](../msh.md)
