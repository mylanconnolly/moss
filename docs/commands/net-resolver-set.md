# net-resolver-set

Choose whose resolvers the machine asks, for everyone, at once.

```sig
net-resolver-set [choice: string, addresses?: [string]]
    -> ok string | err string
```

The choice takes effect in the network service at once and its cache
is emptied. It is not written to the settings file: a caller that wants
it kept writes `resolver:` (and `resolvers:` for `custom`) to
`conf/app/net.msh` as well, as Settings does (see
[`sysconf-write`](sysconf-write.md)).

Whatever is chosen is asked alone. If Quad9 is chosen and does not
answer, names do not resolve (`err timeout`); the network's resolver is
not asked in its place.

## Arguments

| Argument | |
|---|---|
| `choice` | `dhcp`, `quad9`, `cloudflare-malware` or `custom`. |
| `addresses` | For `custom`: the resolvers, four at most. |

## Answers

`ok` with the choice. `err "not allowed"` without the control endpoint;
`err "custom needs the addresses to ask"`; `err "a bad resolver
address"`; `err "a choice is dhcp, custom, quad9 or
cloudflare-malware"`.

## Examples

```msh
(net-resolver-set quad9)?
(net-resolver-set custom ["192.0.2.53"])?
(net-resolver-set dhcp)?
```

## Needs

The network service's control endpoint (`net_control`), an
administrator's.

## See also

- [`net-resolver`](net-resolver.md).
- [Networking, Names](../networking.md#names).
