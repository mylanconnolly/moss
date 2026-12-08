# wifi

Show the state of the wireless connection.

```sig
wifi
    -> result
```

`wifi` asks the network service where its wireless card stands: joined
or not, to which network, and how fast the link is. It only reads, and
does not wait.

## Arguments

None.

## Answers

`ok` with a record:

- `state`: `idle`, `joining`, `proving the passphrase` or `joined`.
- `network`, the name of the network joined or being joined.
- `protected`, whether a key is in use.
- `why`, why the last attempt ended, or `""`. The texts are those
  [`wifi-join`](wifi-join.md) answers.
- `interface`, the interface the card is, such as `net0`, and
  `address`, its IPv4 address, or `""` when it has none.
- `channel`, `standard` (such as `802.11ac`), `width_mhz` and
  `access_point` (the access point's address), as of the join.
- `rate_mbps`, the rate the card is sending at now. It moves with the
  signal.

The last five are `0` or `""` unless the state is `joined`.

`err "this machine's network service drives no Wi-Fi card"` when
there is none. `err "the Wi-Fi card did not come up (the log says at
which step)"` when there is one and it failed to start.

## Examples

```msh
wifi
match (wifi) { ok $s => $s.state; err $e => $e }
let s = (wifi)?
if $s.state == "joined" { echo ("Connected to " + $s.network + ", " + $s.address) }
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

Reading the state needs no more than that.

## See also

- [`wifi-scan`](wifi-scan.md), [`wifi-join`](wifi-join.md), [`wifi-leave`](wifi-leave.md).
- [`net-ifaces`](net-ifaces.md) for the interface's addresses in full.
- [Wi-Fi](../wireless.md).
