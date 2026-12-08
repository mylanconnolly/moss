# from-bits

Fields of given widths, packed into bytes.

```sig
from-bits [widths: [int]] (input: [int])
    -> [int]
```

The other way from [`bits`](bits.md): takes a list of ints and the
width in bits of each, and answers the bytes that hold them, the
first field at the top of the first byte. Each value must fit its
width, and the widths must come to a whole number of bytes.

It is how a message for a device is put together.
[`to-bytes`](to-bytes.md) then makes bytes of the list, to send.

## Arguments

| Argument | |
|---|---|
| `widths` | A list of ints: the bits each value is to take, 1 to 63. One for each value. |
| input | A list of ints: the values. Required. |

## Answers

A list of ints, each a byte.

## Examples

```msh
> [10, 5] | from-bits [4, 4]
165
> [0x7e, 1, 10, 300] | from-bits [8, 4, 4, 16]
126
26
1
44
> [1, 0, 2, 5] | from-bits [1, 1, 2, 4] | to-bytes | len
1
> [16, 0] | from-bits [4, 4]
error: from-bits: value 0 is 16, which does not fit in 4 bits
> [1] | from-bits [4]
error: from-bits: the widths come to 4 bits, which is not a whole number of bytes
```

With a connection:

```msh
send $s ([0x7e, $kind, $chan, $value] | from-bits [8, 4, 4, 16] | to-bytes)
```

## Needs

Nothing. It is part of the language.

## See also

- [`bits`](bits.md) for the other way.
- [`to-bytes`](to-bytes.md) to send what it makes.
- [Bits](../msh-values.md#bits) for the operators.
