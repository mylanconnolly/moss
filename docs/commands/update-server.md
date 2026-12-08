# update-server

Set the server updates are fetched from.

```sig
update-server [url]
    -> ok string | err string
```

Remembers the address in `conf/update.msh` on the system volume,
where it stays across restarts. Each board's files are looked for in
a directory of its own under that address.

## Arguments

| Argument | |
|---|---|
| `url` | The server, as `http://HOST:PORT` or `https://...`. Bare or in double quotes; single quotes are not quotes in msh and would become part of the address. |

## Answers

`ok` with the address. `err` with a sentence when the address does
not begin `http://` or `https://`, or when it could not be saved.

## Examples

```msh
update-server http://192.168.1.20:8642
update-check
```

## Needs

The system shell. These are functions its startup script defines
(`boot/conf/msh/update.msh`), so they exist at the serial console's
prompt and not in a user's session or a script. They stand on what
that shell holds: the network, to fetch; the system volume, where the
server's address and the download are kept; and the update service's
channel, which is the only thing that can write the boot partition.

## See also

- [`update`](update.md), [`update-check`](update-check.md), [`update-now`](update-now.md)
- [Updating](../updating.md)
