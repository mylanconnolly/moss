# wifi-heard

List what the last scan heard, without scanning again.

```sig
wifi-heard
    -> list
```

`wifi-heard` answers the networks the last [`wifi-scan`](wifi-scan.md)
found, as rows for a list in a form. It does not scan and does not
wait, so a form that is drawn many times can call it each time and
scan only when asked.

The rows are the strongest first, one for each name. A network that
hides its name is left out.

## Arguments

None.

## Answers

A list of records, not a result. Each has:

- `id`, the network's name.
- `cells`, three strings: the name, how it is protected (`open`,
  `WPA2 passphrase` or `not one this system does`), and the signal,
  such as `-52 dBm`.

The list is empty when nothing was heard, when the machine has no
wireless card that came up, and when the program does not hold the
control endpoint. It never fails.

## Examples

```msh
(wifi-scan)?
wifi-heard | len
let rows = (wifi-heard)
$rows | map { $it.id }
```

## Needs

A network view, and beside it the network service's control endpoint:
a `net_control` give in the program's unit. The serial system shell is
given it, as are the first start's setup and, in a graphical session,
an administrator's Settings. An ordinary user's programs are not.

## See also

- [`wifi-scan`](wifi-scan.md) does the looking, and answers a table with numbers in it.
- [`wifi-join`](wifi-join.md).
- [Wi-Fi](../wireless.md).
