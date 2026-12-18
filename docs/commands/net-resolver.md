# net-resolver

Whose resolvers name resolution asks, and the filtering ones on offer.

```sig
net-resolver
    -> { choice: string, resolvers: [string], custom: [string], presets: [{ choice: string, label: string, addresses: [string], dot_name: string, blocks_as: string }] }
```

`choice` is the machine's: `dhcp` (the network's, from each lease),
`quad9`, `cloudflare-malware`, `custom` (the addresses in `custom`), or
`auto` (a settings file that says nothing: its own list, then the
network's). `resolvers` are the ones asked now, in order: every choice
but `auto` is asked alone, with nothing standing in when it does not
answer. `presets` are the filtering resolvers on offer: their
addresses, the name their DNS-over-TLS service carries, and how a
blocked name comes back from each (`NXDOMAIN`, `0.0.0.0`).

Any program with a network view may ask.

## Examples

```msh
(net-resolver).choice
(net-resolver).resolvers | join ", "
(net-resolver).presets | select choice label blocks_as
```

## See also

- [`net-resolver-set`](net-resolver-set.md).
- [Networking, Names](../networking.md#names).
