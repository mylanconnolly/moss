# wifi-scan

Look for wireless networks in range.

```sig
wifi-scan
    -> result
```

`wifi-scan` has the card scan and waits until it is done, at most 12
seconds. It then lists what was heard, the strongest first.

A name heard from several access points is one row, with the strongest
signal. A network that hides its name is left out. At most 32 are
listed.

## Arguments

None.

## Answers

`ok` with a table, one row for each network:

- `name`, the network's name. A byte that is not printable shows as
  `?`.
- `signal`, the strength in dBm: a negative number, nearer 0 is
  stronger.
- `channel`.
- `security`: `open`, `WPA2 passphrase`, or `not one this system
  does`.
- `id`, the row's number as text.

`err "not allowed"` when the program does not hold the control
endpoint. `err "this machine has no Wi-Fi card that came up"`. `err
"the scan failed"` or `err "the network service is unreachable"` when
the service stops answering as expected.

## Examples

```msh
wifi-scan
(wifi-scan)? | where security == "WPA2 passphrase" | get name
match (wifi-scan) {
  ok $l => (echo ((str (len $l)) + " networks heard"))
  err $e => (echo ("Looking did not work: " + $e))
}
```

## Needs

A network view, and beside it the network service's control endpoint:
a `net_control` give in the program's unit. The serial system shell is
given it, as are the first start's setup and, in a graphical session,
an administrator's Settings. An ordinary user's programs are not.

## See also

- [`wifi-heard`](wifi-heard.md) for the same list again without scanning.
- [`wifi-join`](wifi-join.md) to join one.
- [Wi-Fi](../wireless.md).
