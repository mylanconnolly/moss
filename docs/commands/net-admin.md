# net-admin

Say whether this program may configure the network.

```sig
net-admin
    -> bool
```

`net-admin` is `true` when the program holds the network service's
control endpoint, and `false` when it holds a network view alone. It
asks nothing of the service.

It is there for a page that shows the interfaces to everyone and the
fields to change them only to someone who can.

## Arguments

None.

## Answers

A `bool`, not a result.

## Examples

```msh
net-admin
echo ("network " + (match (net-admin) { true => "editable"; _ => "read-only" }))
if (net-admin) { (net-configure 0 { mode: dhcp })? }
```

## Needs

A network view, for the command to exist. It answers `true` only
where the unit also has a `net_control` give: the serial system shell,
the first start's setup, an administrator's Settings.

## See also

- [`net-configure`](net-configure.md) is what the answer allows.
- [`net-ifaces`](net-ifaces.md) to read the interfaces, which any view may.
