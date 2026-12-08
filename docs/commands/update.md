# update

Bring this system up to date from the update server, after asking.

```sig
update
    -> ok string | err string
```

Asks the update server what it has. If that is newer than what is
running, it shows the two versions, who vouches for the update and
what changed, and asks whether to install it. On a yes it fetches each
file the manifest names, checks each against the manifest, and hands
the directory to the update service, which checks everything again
itself before it writes the boot partition and reads it back.

Nothing changes until the machine restarts. The version that is
running keeps running.

The manifest is shown only after the update service has said it would
take it, so the changes listed are ones the system's update key
vouches for (or, on a system built without a key, are plainly marked
as vouched for by nobody).

## Arguments

None.

## Answers

`ok` with a sentence: the server has nothing newer; `not installed`
after a no; or that the new version is on the boot partition, read
back and checked, and a restart will run it.

`err` with a sentence saying what went wrong: no server has been
set; the server answered something other than 200; the update service
would not take the manifest (unsigned on a system that takes signed
updates only, signed by another key, altered, for another board, or
older than what is running). Also: a file did not arrive as the manifest
describes it, in which case nothing was written.

## Examples

```msh
update
power restart
```

## Needs

The system shell. These are functions its startup script defines
(`boot/conf/msh/update.msh`), so they exist at the serial console's
prompt and not in a user's session or a script. They stand on what
that shell holds: the network, to fetch; the system volume, where the
server's address and the download are kept; and the update service's
channel, which is the only thing that can write the boot partition.

## See also

- [`update-check`](update-check.md) to look without installing.
- [`update-now`](update-now.md) to install without being asked.
- [`update-server`](update-server.md) to say where updates come from.
- [`power`](power.md), [`restart-with`](restart-with.md)
- [Updating](../updating.md)
