# to-ints

Bytes as a list of ints.

```sig
to-ints [bytes?: bytes] (input?: bytes)
    -> [int]
```

Each byte as an int from 0 to 255, in order. It is the form to take
bytes apart in: a list can be indexed, cut with
[`chunk`](chunk.md), and matched against a pattern.

## Arguments

| Argument | |
|---|---|
| `bytes` | The bytes, when they are not taken from the pipe. Give one or the other. |
| input | The same, from the pipe. |

## Answers

A list of ints, one for each byte.

## Examples

```msh
> "hi" | to-bytes | to-ints
104
105
> "hi" | to-bytes | to-ints | map { $it + 1 } | to-bytes | from-bytes
ij
> match ("AB" | to-bytes | to-ints) { [0x41, $second] => $second; _ => 0 }
66
> "hi" | to-ints
error: to-ints: input is hi, not bytes
```

## Needs

Nothing. It is part of the language.

## See also

- [`to-bytes`](to-bytes.md) for the other way.
- [`chunk`](chunk.md)
- [`recv-bytes`](recv-bytes.md)
- [Values and types](../msh-values.md#bytes)
