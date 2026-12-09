# update-verify

Ask the update service whether it would take an update.

```sig
update-verify [dir: string]
    -> ok any | err string
```

`update-verify` hands the update service a read-only view of a folder
and asks about the manifest in it, `manifest.msh`. The service checks
the manifest's signature, `manifest.sig`, against the key this system
trusts, reads the manifest, and checks that it is for this board.
Nothing is written.

It is what to show a person before asking whether to install: what the
update is, and whether anyone vouches for it. Whether the files beside
the manifest are right, and whether the update is newer than what is
running, are checked by [`update-apply`](update-apply.md).

## Arguments

| Argument | |
|---|---|
| `dir` | The folder holding the manifest, as a path in this program's view, at most 200 bytes. |

## Answers

`ok` with `{ signed, board, version, build }`, read from the manifest.
`signed` is `true` when the signature is this system's update key's. It
is `false` only on a system built to take unsigned updates.

`err` with the service's reason: `the directory has no manifest that can
be read`, `the update is not signed, and this system takes signed
updates only`, `the update's signature is not a signature`, `the update
is not signed by this system's update key; nothing of it was read`, `the
manifest is not one this system reads`, `the update is for another
board`.

`err no update service here: ...` when init has no `sysupdate` unit or
could not start it. `err init did not answer` when init cannot be
reached. `err no such directory` when the folder is not in this
program's view, and `err a directory's path expected` for an empty path
or one over 200 bytes. `err the update service did not take the
directory` or `err the update service vanished; ...` when the service
fails.

## Examples

```msh
let seen = (update-verify state/update)?
if $seen.signed { "signed by this system's update key" } else { "NOT signed" }
match (update-verify state/update) { ok $m => $m.version; err $why => $why }
```

## Needs

Init's channel, an init that has a `sysupdate` unit, and a filesystem
view to hand the folder from. The update service starts only on a system
that was started from a disk with a boot partition. An application in a session reaches that unit through the
machine's init, which only an administrator's session is handed;
anywhere else in a session the command answers `err`.

The command holds nothing of the boot partition. The update service is
its one writer, and it trusts nothing the caller says: it reads the
folder itself.

## See also

- [`update-digest`](update-digest.md) and [`update-apply`](update-apply.md), the next two steps.
- [Updating](../updating.md) for the `update` command that drives all three.
