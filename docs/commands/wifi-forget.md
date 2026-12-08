# wifi-forget

Remove a network from the saved list.

```sig
wifi-forget [name: string]
    -> result
```

`wifi-forget` takes one network out of the list of those this machine
joins by itself, writes the list back to the system's settings, and
has the network service read it again.

It does not leave the network. One that is joined now stays joined
until [`wifi-leave`](wifi-leave.md).

## Arguments

| Argument | |
|---|---|
| `name` | The network's name, as [`wifi-saved`](wifi-saved.md) shows it. |

## Answers

`ok` with a line of text saying it was forgotten.

`err "no saved network has that name"` when it is not in the list.
`err "this program does not hold the system's settings"` when the
program cannot keep the list at all. `err "the saved networks' file
could not be read"` or `err "the settings file could not be written"`
when the file fails.

## Examples

```msh
wifi-saved
(wifi-forget "the network's name")?
match (wifi-forget "the network's name") { ok _ => (echo "gone"); err $e => (echo $e) }
```

## Needs

A network view, the network service's control endpoint (`net_control`)
and the system's settings writable (a `conf` give that is not
read-only). The serial system shell holds all three, as do the first
start's setup and an administrator's Settings.

## See also

- [`wifi-saved`](wifi-saved.md) for the list.
- [`wifi-join`](wifi-join.md) puts a network in it.
- [Wi-Fi](../wireless.md).
