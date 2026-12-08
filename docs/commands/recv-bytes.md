# recv-bytes

A connection's bytes, one at a time, as they are asked for.

```sig
recv-bytes [socket?: handle socket | handle tls] (input?: handle socket | handle tls)
    -> [int]
```

Answers what comes over a connection as a list of ints, each a byte
from 0 to 255. The list is
[still to be made](../msh-pipelines.md#when-the-work-is-done): nothing
is read until a byte is asked for, and the list ends when the peer
closes. So a pipeline takes exactly the bytes it wants: a header of
four, frames of a fixed length with [`chunk`](chunk.md), everything up
to a mark with [`take-while`](take-while.md).

A frame taken this way is a list of ints, which
[`match`](../msh-control.md#match) takes apart by position.

A connection is read onward only, as with
[`recv-lines`](recv-lines.md): what arrived after the last byte taken
is kept for whoever reads the connection next (`recv-bytes`,
`recv-lines` or [`recv`](recv.md)), and asking again goes on from
where the last one stopped.

## Which to use

Every byte taken this way is an item in a pipeline, and each step
that calls a function calls it once for that item. That is what makes
a message easy to take apart, and it is the cost: a megabyte is a
million items.

| What is coming | Use | Why |
|---|---|---|
| Messages with a layout: a header and a body, fixed frames, a device's readings | `recv-bytes`, with `first N`, `chunk N` and `match` | The bytes are wanted one by one, and there are few of them. |
| Text a line at a time: a protocol's replies, a log | [`recv-lines`](recv-lines.md) | One item a line, not one a byte. |
| A large body that is only stored or passed along: a download, a file sent on | [`recv`](recv.md) | A block of up to 32 KB at a call, and nothing done to each byte. |
| A header, then a large body | `recv-bytes | first N` for the header, then `recv` for the rest | What was read ahead goes to the next reader, so the two can be mixed on one connection. |

As a measure, on the machine moss is built on a million bytes cut into
four-byte frames and matched takes about a fifth of a second, and each
further step that calls a function for every byte adds about as much
again; counting them without calling anything takes a thirtieth. A
Raspberry Pi is slower. A device that sends a few hundred bytes a
second is nowhere near any of this. A megabyte a second is, and wants
`recv`.

Memory is not the cost: a byte is given back when the pipeline is done
with it, however many go by.

## Arguments

| Argument | |
|---|---|
| `socket` | The connection: a `socket` or a `tls` handle. Optional when one comes in from a pipe. |
| input | The connection, in place of the argument. |

## Answers

A list of ints, made as the bytes arrive.

On a `socket` a byte is waited for as long as it takes. On a `tls`
connection 30 seconds with nothing is an error. An error while bytes
are being taken ends the line; `try` turns it into an `err`.

A program can have eight connections with something kept for the next
reader at once.

## Examples

```msh
let s = (connect 10.0.2.100 9000)?
let header = ($s | recv-bytes | first 4)
let size = ($header.2 * 256 + $header.3)
let body = ($s | recv-bytes | first $size | to-bytes)

def reading [f] {
  match $f {
    [0x7e, 0x01, $hi, $lo] => ($hi * 256 + $lo)
    [0x7e, $kind, ..$rest] => 0
    _ => -1
  }
}
$s | recv-bytes | chunk 4 | each { note (str (reading $it)) }
$s | recv-bytes | skip-while { $it != 0x7e } | chunk 4 | first
$s | recv-bytes | take-while { $it != 0 } | to-bytes | from-bytes
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist.

## See also

- [`chunk`](chunk.md) to cut the bytes into frames.
- [`to-bytes`](to-bytes.md) to put a message together, and to turn a
  list of ints back into bytes.
- [`recv-lines`](recv-lines.md) for a connection's lines.
- [`recv`](recv.md) for the bytes a block at a time.
