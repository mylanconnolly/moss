# bits

Bytes, or one int, cut into fields by their widths in bits.

```sig
bits [widths: [int]] (input: int | bytes | [int])
    -> [int]
```

Takes a run of bits and answers the fields in it as a list of ints.
The widths say how many bits each field has, in order, counted from
the top bit of the first byte. They must come to exactly the bits
there are: eight for each byte.

It is how a message whose fields are narrower or wider than a byte is
taken apart, and the list it answers is what
[`match`](../msh-control.md#match) matches by position. For one or
two flags, the [bit operators](../msh-values.md#bits) may be shorter.

Given one int, the int is taken as a run of as many bits as the
widths come to, and must fit in them.

A field that runs over several bytes is read with its high byte
first. For a device that sends the low byte first, take the bytes as
fields of 8 and join them: `($hi shift-left 8) bit-or $lo`.

## Arguments

| Argument | |
|---|---|
| `widths` | A list of ints: the bits in each field, 1 to 63. |
| input | Bytes, a list of ints that are bytes (0 to 255), or one int. Required. |

## Answers

A list of ints, one for each width. None is negative.

## Examples

```msh
> 0xA5 | bits [4, 4]
10
5
> 0xA5 | bits [1, 1, 2, 4]
1
0
2
5
> [0x7e, 0x1a, 0x01, 0x2c] | bits [8, 4, 4, 16]
126
1
10
300
> "AB" | to-bytes | bits [4, 12]
4
322
> match ([0x7e, 0x1a, 0x01, 0x2c] | bits [8, 4, 4, 16]) { [0x7e, 1, $chan, $value] => [$chan, $value]; _ => [] }
10
300
> [1, 2] | bits [8, 4]
error: bits: the widths come to 12 bits and there are 16 (2 bytes)
> 0xA5 | bits [4, 3]
error: bits: 165 does not fit in the 7 bits the widths come to
```

With a connection:

```msh
$s | recv-bytes | chunk 4 | each { note ($it | bits [8, 4, 4, 16] | to-data) }
```

## Needs

Nothing. It is part of the language.

## See also

- [`from-bits`](from-bits.md) for the other way.
- [`chunk`](chunk.md), [`recv-bytes`](recv-bytes.md), [`to-ints`](to-ints.md)
- [Bits](../msh-values.md#bits) for the operators.
