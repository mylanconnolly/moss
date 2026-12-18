# resolve

Look up the addresses of a name.

```sig
resolve [name: string]
    -> ok [string] | err (would_block | denied | refused | closed | bad | no_space | nxdomain | timeout | no_resolver | blocked | error)
```

`resolve` asks the network service's resolver for the name and waits
for the answer. It answers up to eight addresses, IPv4 and IPv6, as
text.

`connect`, `udp-send`, `tls-connect` and `fetch` resolve names by
themselves. `resolve` is for seeing the addresses.

## Arguments

| Argument | |
|---|---|
| `name` | The name to look up, 1 to 255 bytes. |

## Answers

`ok` with a list of addresses as strings.

`err nxdomain` when the name does not exist or has no address. `err
timeout` when no resolver answered. `err no_resolver` when none is
configured. `err refused` when a resolver declined to answer. `err
bad` when the name is empty, too long or not a name. `err no_space`
when too many lookups are in flight.

The other words are the network protocol's and are not expected from
`resolve`.

## Examples

```msh
let www = (resolve www.moss.test)?
(resolve node1.moss.test)? | len
match (resolve nope.moss.test) {
  ok $a => (echo "found: ${a}")
  err nxdomain => (echo "no such name")
  err $e => (echo "lookup failed: ${e}")
}
```

## Needs

A network view: a `net` give in the program's unit. Without one the
command does not exist. The serial system shell has a view where the
machine's network service runs, a script has one when its unit gives
it, and in a graphical session an app has one when its unit asks for
the session's.

## See also

- [`connect`](connect.md) takes a name directly.
- [`net-ifaces`](net-ifaces.md) shows the resolvers in use.
- [Networking](../networking.md#names).
