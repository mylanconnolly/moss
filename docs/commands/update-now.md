# update-now

Install what the update server has without asking.

```sig
update-now
    -> ok string | err string
```

What `update` does after a yes: fetches the files the manifest
names, checks them, and has the update service install them. It does
not ask, and it does not first compare versions itself. The update
service still refuses a manifest older than what is running, as it
refuses anything else it would not take.

For a machine that updates with nobody at it.

## Arguments

None.

## Answers

`ok` with a sentence saying the new version is on the boot
partition, read back and checked.

`err` with a sentence saying what went wrong: no server has been
set; the server answered something other than 200; the update service
would not take the manifest (unsigned on a system that takes signed
updates only, signed by another key, altered, for another board, or
older than what is running). Also: a file did not arrive as the manifest
describes it, in which case nothing was written.

## Examples

```msh
update-now
match (update-now) { ok _ => (power restart); err $why => (note $why) }
```

## Needs

The system shell. These are functions its startup script defines
(`boot/conf/msh/update.msh`), so they exist at the serial console's
prompt and not in a user's session or a script. They stand on what
that shell holds: the network, to fetch; the system volume, where the
server's address and the download are kept; and the update service's
channel, which is the only thing that can write the boot partition.

## See also

- [`update`](update.md), [`update-check`](update-check.md), [`update-server`](update-server.md)
- [`update-apply`](update-apply.md), the update service's install that this carries.
- [Updating](../updating.md)
