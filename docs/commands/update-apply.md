# update-apply

Have the update service apply the update in a folder.

```sig
update-apply [dir: string]
    -> ok any | err string
```

`update-apply` hands the update service a read-only view of a folder
holding an update's manifest, its signature and the files the manifest
names, and asks for it to be applied. The service decides from what it
reads there. It checks the signature, that the manifest is for this
board and is not older than the system that is running, that it names
only files an update may replace, and that each file has the size and
SHA-256 the manifest gives. Only then is anything written.

Each file is written to the boot partition so that the partition holds
the old file or the new one, whole, whenever the write stops. It is then
read back and hashed again. `update-apply` returns when that is done.
The new version runs from the next start: use [`power`](power.md) to
restart.

Getting the files into the folder is the caller's work, and none of it
is trusted.

## Arguments

| Argument | |
|---|---|
| `dir` | The folder holding `manifest.msh`, `manifest.sig` and the files, as a path in this program's view, at most 200 bytes. |

## Answers

`ok` with `{ state, version, build, signed }`: `state` is `done`, and
`signed` says whether the update carried this system's key's signature.

`err` with the service's reason. Every reason
[`update-verify`](update-verify.md) gives, and: `the update is older
than the system that is running`, `the manifest names a file an update
does not replace`, `a file the manifest names is not in the directory`,
`a file is not the size the manifest gives`, `a file is not the one the
manifest describes (SHA-256 differs)`. In all of these nothing was
written.

From the writing: `the boot partition has no room for the new file
beside the old`, `writing the boot partition failed`, `the new file
could not be read back`, and `the new file does not read back as
written; do not restart on it`.

`err no update service here: ...` when init has no `sysupdate` unit or
could not start it. `err init did not answer` when init cannot be
reached. `err no such directory` when the folder is not in this
program's view, and `err a directory's path expected` for an empty path
or one over 200 bytes. `err the update service did not take the
directory` or `err the update service vanished; ...` when the service
fails.

## Examples

```msh
let r = (update-apply state/update)?
echo ("moss " + $r.version + " is on the boot partition; restart to run it")
if (confirm "Restart now?") { power restart }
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

- [`update-verify`](update-verify.md) and [`update-digest`](update-digest.md), the steps before.
- [`power`](power.md) to restart into the new version.
- [Updating](../updating.md) for the `update` command that drives all three.
