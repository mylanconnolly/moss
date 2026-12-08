# update-check

Say whether the update server has something newer.

```sig
update-check
    -> ok string | err string
```

Fetches the server's manifest and its signature, has the update
service say whether it would take it, and compares it with what is
running. Nothing is installed and no file but the manifest is
fetched.

## Arguments

None.

## Answers

`ok` with a sentence: that the server has nothing newer, or the
version running, the version available, who vouches for it, and the
list of changes.

`err` with a sentence saying what went wrong: no server has been
set; the server answered something other than 200; the update service
would not take the manifest (unsigned on a system that takes signed
updates only, signed by another key, altered, for another board, or
older than what is running).

## Examples

```msh
update-check
match (update-check) { ok $said => $said; err $why => ("cannot check: " + $why) }
```

## Needs

The system shell. These are functions its startup script defines
(`boot/conf/msh/update.msh`), so they exist at the serial console's
prompt and not in a user's session or a script. They stand on what
that shell holds: the network, to fetch; the system volume, where the
server's address and the download are kept; and the update service's
channel, which is the only thing that can write the boot partition.

## See also

- [`update`](update.md), [`update-now`](update-now.md), [`update-server`](update-server.md)
- [`update-verify`](update-verify.md), the update service's check that this carries.
- [Updating](../updating.md)
