# Wi-Fi

## In one breath

On a Raspberry Pi 5, moss can join a wireless network that uses WPA2
with a passphrase, or an open one. You choose a network once, either
in the first start's setup or with a command at the shell, and from
then on the machine joins it by itself whenever it is in range. The
passphrase is turned into a key on the spot and only the key is kept.

## Joining a network

During the first start, the **Network** step lists what is in range;
see [getting started](getting-started.md).

At any time afterwards, at the serial shell:

```
msh> wifi-scan
msh> wifi-join "the network's name"
passphrase:
msh> wifi
```

`wifi-join` asks for the passphrase without showing it. `wifi` then
says where things stand: joined or not, to which network, the address
it was given, and the link's speed.

## The commands

| Command | What it does |
|---|---|
| `wifi` | The state now: the network, the address, signal and rate. |
| `wifi-scan` | Looks for networks (up to twelve seconds) and lists them, strongest first, with how each is protected. |
| `wifi-join NAME` | Joins. Uses the saved key if this network was joined before; otherwise asks for the passphrase. |
| `wifi-join NAME PASSPHRASE` | The same with the passphrase given. It is shown as you type it; the form above is not. |
| `wifi-leave` | Leaves the network joined now. |
| `wifi-saved` | The networks this machine joins by itself. |
| `wifi-forget NAME` | Removes one from that list. |

A name with spaces goes in quotes.

## How it works

The Wi-Fi chip and the wired Ethernet are both driven by the network
service, a single sandboxed program; nothing else touches either
device. Programs that only use the network are given a view of it, and
cannot change how it is set up. The commands above need more than
that: the service's control endpoint, which is handed to the serial
shell and to an administrator's session, and to nothing else.

Saved networks are kept with the system's settings, as a name and a
key. The network service reads the list when it starts and joins the
strongest saved network it can hear. If that network goes away it is
joined afresh when it returns.

With a cable plugged in as well, both get an address, and what the
machine sends goes out by the cable while it is in.

## Known limits

- **WPA2 with a passphrase, or open.** WPA3, and networks that sign
  you in with a user name, are listed as "not one this system does".
- A network that hides its name cannot be joined by name.
- One list of saved networks for the machine, not one per user.
- `wifi-forget` does not leave the network if it is the one joined
  now; use `wifi-leave` too.
- There is no Wi-Fi page in Settings yet. Settings shows the
  interfaces and their addresses; choosing a network is the commands
  above or the first start's step.
- The machine does not move between access points of one network by
  itself; it stays with the one it joined until that is lost.
- The first join after a start is sometimes refused by the chip and
  taken on the second ask, which the service makes by itself. The
  reason is not known.

## Dig deeper

- [Networking](networking.md): the network service, views and
  sockets.
- [Devices and drivers](drivers.md): how one program comes to own a
  device.
