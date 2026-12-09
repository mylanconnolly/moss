# update-digest

The size and SHA-256 of a file, as the update service reads it.

```sig
update-digest [dir: string, file: string]
    -> ok any | err string
```

`update-digest` hands the update service a read-only view of a folder
and asks it to hash one file there. A script that has downloaded an
update's files uses it to compare each with the manifest before asking
for the update to be applied.

It is a convenience for the caller. [`update-apply`](update-apply.md)
hashes every file again itself and relies on none of this.

## Arguments

| Argument | |
|---|---|
| `dir` | The folder holding the file, as a path in this program's view, at most 200 bytes. |
| `file` | The file's name in that folder. A name with a slash or a backslash in it is refused. |

## Answers

`ok` with `{ size, sha256 }`: the size in bytes and the digest as hex
text.

`err no such file in the directory handed over`, `err the file could not
be read`, `err digest takes a file's name in the directory handed over`
for a name that is a path, and `err the file's name is too long`.

`err no update service here: ...` when init has no `sysupdate` unit or
could not start it. `err init did not answer` when init cannot be
reached. `err no such directory` when the folder is not in this
program's view, and `err a directory's path expected` for an empty path
or one over 200 bytes. `err the update service did not take the
directory` or `err the update service vanished; ...` when the service
fails.

## Examples

```msh
let d = (update-digest state/update kernel8.img)?
if $d.sha256 != $f.sha256 { (err ($f.name + " did not arrive as the manifest describes it"))? }
(update-digest state/update manifest.msh)?.size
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

- [`update-verify`](update-verify.md) before it, [`update-apply`](update-apply.md) after.
- [`fetch`](fetch.md) to get the files into the folder.
- [Updating](../updating.md).
