# wifi-tally

Show how the wireless card is driven and what it counted.

```sig
wifi-tally
    -> result
```

`wifi-tally` answers a block of text the network service's wireless
driver writes about itself: how the card is being driven and the
counts it has kept. It is for finding out why a link is slow or
failing, and is meant to be read, not taken apart.

## Arguments

None.

## Answers

`ok` with the text, at most 2048 bytes.

`err "this machine's network service drives no Wi-Fi card"` when
there is none. `err "the network service is unreachable"` when it does
not answer.

## Examples

```msh
wifi-tally
let t = (wifi-tally)?
match (wifi-tally) { ok $t => (echo $t); err $e => (echo $e) }
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

Reading the tally needs no more than that.

## See also

- [`wifi`](wifi.md) for the state of the connection.
- [Wi-Fi](../wireless.md).
