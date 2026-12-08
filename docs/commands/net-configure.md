# net-configure

Set how one network interface gets its addresses.

```sig
net-configure [index: int, config: record]
    -> result
```

`net-configure` hands a configuration to the network service, which
applies it to the interface at once. The interface's resolvers and
DHCP lease are dropped first.

It changes the running service only. It does not write the settings
file, so a caller that wants the change kept writes it as well (see
[`sysconf-write`](sysconf-write.md)).

## Arguments

| Argument | |
|---|---|
| `index` | Which interface, by its `index` in [`net-ifaces`](net-ifaces.md). |
| `config` | A record. `mode` is required: `static`, `dhcp` or `off`. `address` is the IPv4 address as `a.b.c.d/nn` (no `/nn` means `/24`). `gateway` is the IPv4 gateway. `address6` is the IPv6 address as `x::y/nn` (no `/nn` means `/64`). `gateway6` is the IPv6 gateway. `resolvers` is a list of addresses, of which the first four are used. A key left out, or given as `""`, is not set. |

## Answers

`ok` with the interface's index.

`err "not allowed"` when the program does not hold the control
endpoint. `err "bad configuration or no such interface"` when the
service turns it down: there is no interface of that index, or the
mode is `static` and no address was given.

An `err` naming the key when the record is wrong: `a mode is required:
static, dhcp or off`, `a mode is a word`, `a mode is static, dhcp or
off`, `a bad IPv4 address (a.b.c.d/nn)`, `a bad gateway address`, `a
bad IPv6 address (x::y/nn)`, `a bad IPv6 gateway`, `a bad resolver
address`.

`err "the network service is unreachable"` when it does not answer.

## Examples

```msh
(net-configure 1 { mode: static, address: "10.0.3.15/24", gateway: "10.0.3.2" })?
(net-configure 0 { mode: dhcp })?
match (net-configure 1 { mode: static, address: "10.0.3.15/24", resolvers: ["10.0.3.3"] }) {
  ok $i => (echo "applied")
  err $e => (echo "not applied: ${e}")
}
```

## Needs

A network view, and beside it the network service's control endpoint:
a `net_control` give in the program's unit. The serial system shell is
given it, as are the first start's setup and, in a graphical session,
an administrator's Settings. An ordinary user's programs are not.

## See also

- [`net-ifaces`](net-ifaces.md) to see the result.
- [`net-admin`](net-admin.md) to ask first whether it is allowed.
- [Networking](../networking.md#interfaces-2026-09-17).
