# wifi-saved

List the wireless networks this machine joins by itself.

```sig
wifi-saved
    -> result
```

`wifi-saved` reads the saved networks from the system's settings.
These are the ones [`wifi-join`](wifi-join.md) joined and kept. Keys
are never shown.

## Arguments

None.

## Answers

`ok` with a table, one row for each network:

- `name`, the network's name. A byte that is not printable shows as
  `?`.
- `protected`, `true` when a key is saved for it, `false` for an open
  network.

No networks saved is an empty table.

`err "this program does not hold the system's settings"` when the
program cannot read the list at all. `err "the saved networks' file
could not be read"` when the file fails.

## Examples

```msh
wifi-saved
(wifi-saved)? | where protected | get name
(wifi-saved)? | len
```

## Needs

A network view, the network service's control endpoint (`net_control`)
and the system's settings writable (a `conf` give that is not
read-only). The serial system shell holds all three, as do the first
start's setup and an administrator's Settings.

## See also

- [`wifi-forget`](wifi-forget.md) removes one.
- [`wifi-join`](wifi-join.md) adds one.
- [Wi-Fi](../wireless.md).
