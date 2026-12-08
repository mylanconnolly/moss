# recv-lines

A connection's lines, as they arrive and as they are asked for.

```sig
recv-lines [socket?: handle socket | handle tls] (input?: handle socket | handle tls)
    -> [string]
```

Answers what comes over a connection as a list of lines. The list is
[still to be made](../msh-pipelines.md#when-the-work-is-done): nothing
is read until a line is asked for, each line is given back when the
pipeline is done with it, and the list ends when the peer closes. So
a pipeline can take one line, or the lines up to a blank one, or go
through everything a peer sends however much that is.

A line's end is not part of the line, and may be `\n` or `\r\n`. The
last line is a line whether or not it has an end.

A connection is read onward only. Two things follow.

- **What was read past the last line taken is kept**, for whoever
  reads the connection next: another `recv-lines`, or a
  [`recv`](recv.md). `recv-lines | first` takes the status line of a
  reply and leaves the headers to be asked for.
- **Asking again goes on from where the last one stopped.** It does
  not start over, as a list or a file's lines would.

## Arguments

| Argument | |
|---|---|
| `socket` | The connection: a `socket` or a `tls` handle. Optional when one comes in from a pipe. |
| input | The connection, in place of the argument. |

## Answers

A list of strings, made as the lines arrive.

On a `socket` a line is waited for as long as it takes. On a `tls`
connection 30 seconds with nothing is an error. An error while the
lines are being taken (the network service gone, a TLS failure, a
timeout) ends the line; `try` turns it into an `err`.

A program can have eight connections with something kept for the next
reader at once.

A line is one item in the pipeline, so text is cheap to go through
this way. For data that is not lines, see
[which to use](recv-bytes.md#which-to-use).

## Examples

```msh
let s = (connect 10.0.2.100 9000)?
send $s "status\r\n"
let answer = ($s | recv-lines | first)
$s | recv-lines | take-while { $it != "" }
$s | recv-lines | each { note $it }
$s | recv-lines | filter { ($it | len) > 0 } | reduce 0 { $acc + 1 }
for line in (recv-lines $s) { note $line }
match (try { $s | recv-lines | first }) { ok $l => $l; err $e => "failed: ${e}" }
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist.

## See also

- [`recv`](recv.md) for the bytes as they come.
- [`recv-bytes`](recv-bytes.md) for them one at a time, to match on.
- [`read-lines`](read-lines.md) for a file's lines.
- [`send`](send.md) for the other direction.
- [When the work is done](../msh-pipelines.md#when-the-work-is-done)
