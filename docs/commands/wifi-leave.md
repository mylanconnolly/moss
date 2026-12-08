# wifi-leave

Leave the wireless network joined now.

```sig
wifi-leave
    -> result
```

`wifi-leave` has the network service leave the network it is joined
to. It answers at once.

The network stays in the saved list. [`wifi-forget`](wifi-forget.md)
takes it out.

## Arguments

None.

## Answers

`ok "left"`.

`err "not allowed"` when the program does not hold the control
endpoint. `err "this machine has no Wi-Fi card that came up"` when
there is nothing to leave with. `err "the network service is
unreachable"` when it does not answer.

## Examples

```msh
wifi-leave
(wifi-leave)?
match (wifi-leave) { ok _ => (echo "left"); err $e => (echo $e) }
```

## Needs

A network view, and beside it the network service's control endpoint:
a `net_control` give in the program's unit. The serial system shell is
given it, as are the first start's setup and, in a graphical session,
an administrator's Settings. An ordinary user's programs are not.

## See also

- [`wifi-join`](wifi-join.md), [`wifi`](wifi.md).
- [`wifi-forget`](wifi-forget.md) to stop joining it at the next start too.
- [Wi-Fi](../wireless.md).
