# net-ifaces

List the network interfaces and their addresses.

```sig
net-ifaces
    -> list
```

One record for each interface the network service drives, at most
eight. Any program with a network view may read them.

## Arguments

None.

## Answers

A list of records, not a result. Each has:

- `index`, the interface's number, and `name`.
- `mac`, the card's address as `aa:bb:cc:dd:ee:ff`.
- `mode`: `static`, `dhcp` or `off`.
- `up`, whether the interface has an address.
- `address`, `prefix` and `gateway` for IPv4. `address` is `""` while
  the interface is not up, `gateway` is `""` when there is none.
- `address6`, `prefix6` and `gateway6` for IPv6, `""` when not set.
- `resolvers` and `time_servers`, lists of addresses.
- `lease`, the DHCP lease in seconds.
- `rx` and `tx`, frames received and sent.
- `id` and `cells`, for showing the list in a form: the index as text,
  and the name, the mode in words, the address and the gateway.

The line fails with `net-ifaces: the network service is unreachable`
when the service does not answer.

## Examples

```msh
net-ifaces
net-ifaces | where up | get address
let net0 = (net-ifaces | find (fn [f] { $f.index == 0 }))
echo ($net0.address + "/" + (str $net0.prefix) + " via " + $net0.gateway)
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

## See also

- [`net-configure`](net-configure.md) to change one.
- [`wifi`](wifi.md) for the wireless side of an interface.
- [Networking](../networking.md#interfaces-2026-09-17).
