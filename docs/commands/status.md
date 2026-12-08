# status

Say what state a socket or listener is in.

```sig
status [handle?: handle] (input?: handle)
    -> closed | listening | connecting | handshaking | established | peer_closed | bound
```

`status` asks the network service where the handle stands and answers
one word. It does not wait.

## Arguments

| Argument | |
|---|---|
| `handle` | The handle to ask about. Optional when one comes in from a pipe. |
| input | The handle, in place of the argument. |

## Answers

A word, not a result:

- `closed`: the handle was closed, or the service no longer knows it.
- `listening`: a listener.
- `connecting`: a connection this side opened that is not yet made.
- `handshaking`: a connection arriving that is not yet made.
- `established`: a connection, open both ways.
- `peer_closed`: the peer has closed. What it sent can still be read.
- `bound`: a UDP socket.

A `tls` connection is `established` or `closed`. A worker made by
`spawn` answers `alive` or `closed`.

Given no handle, or a value that is not one, the line fails.

## Examples

```msh
let l = (listen 7778)?
status $l
let c = (connect ::1 7778)?
$c | status
if (status $c) != established { (err "not connected")? }
```

## Needs

For sockets, a network view, since that is where they come from.

## See also

- [`close`](close.md).
- [`connect`](connect.md), [`listen`](listen.md), [`udp-bind`](udp-bind.md) make the handles.
