# wifi-join

Join a wireless network and wait for the outcome.

```sig
wifi-join [name: string, passphrase?: string]
    -> result
```

`wifi-join` has the network service join the network and waits, up to
30 seconds, until it is joined or the service says why not.

Where the key comes from depends on what is given. With a passphrase,
from that. With `""`, there is none: the network is open. With no
second argument, the saved key is used if the network was joined
before. Otherwise the last scan decides: a network heard as open is
joined without a key, and for any other the passphrase is asked for
at the console and not shown. A program with no console, such as a
script, cannot ask, and answers an `err` in its place.

Once joined, the network is saved to the system's settings where the
program holds them writable, and the service joins it by itself from
then on. The passphrase itself is not kept, only the key made from it.

## Arguments

| Argument | |
|---|---|
| `name` | The network's name, 1 to 32 bytes. A name with spaces goes in quotes. |
| `passphrase` | The passphrase, 8 to 63 characters, or `""` for an open network. Left out, the saved key is used, or the passphrase is asked for. |

## Answers

`ok` with the record [`wifi`](wifi.md) answers, its `state` now
`joined`.

`err` with a sentence otherwise:

- `not allowed`: the program does not hold the control endpoint.
- `this machine has no Wi-Fi card that came up`.
- `a network's name is 1 to 32 bytes`, `a passphrase is 8 to 63
  characters`, `no passphrase given`.
- `the network's passphrase is needed: wifi-join NAME PASSPHRASE`:
  there is no console to ask at.
- `that network is protected in a way this system does not do (it
  does WPA2 with a passphrase)`.
- Why the join ended: `no network of that name answered`, `the
  network did not take the passphrase`, `the network is gone`, `left`,
  `the network is not protected the way that was asked for`, `the card
  failed`, `the network's handshake did not match what it announced`.
- `the network did not take the saved key`, with advice to
  `wifi-forget` it and join again.
- `no outcome in 30 seconds`.
- `joined, and not saved:` and the reason. The network is joined, and
  the saved list could not be read, is full or could not be written.

## Examples

```msh
(wifi-scan)?
wifi-join "the network's name"
match (wifi-join "the network's name" $pass) {
  ok $s => (echo ("Joined, address " + $s.address))
  err $e => (echo ("Not joined: " + $e))
}
wifi-join "an open network's name" ""
```

## Needs

A network view, and beside it the network service's control endpoint:
a `net_control` give in the program's unit. The serial system shell is
given it, as are the first start's setup and, in a graphical session,
an administrator's Settings. An ordinary user's programs are not.

To save the network, the system's settings writable as well (a `conf`
give). To be asked for the passphrase, a console: the shell has one, a
script does not.

## See also

- [`wifi-scan`](wifi-scan.md) to see what is in range first.
- [`wifi`](wifi.md), [`wifi-leave`](wifi-leave.md).
- [`wifi-saved`](wifi-saved.md), [`wifi-forget`](wifi-forget.md) for the saved list.
- [Wi-Fi](../wireless.md#joining-a-network).
