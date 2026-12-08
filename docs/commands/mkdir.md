# mkdir

Make a folder.

```sig
mkdir [path: string]
    -> ok nothing | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`mkdir` makes one folder. The folder it goes in must exist already:
`mkdir a/b` does not make `a`. Making a folder that is already there
is not an error.

## Arguments

| Argument | |
|---|---|
| `path` | The folder to make, counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |

## Answers

`ok` with nothing when the folder is there, whether it was made now
or before.

`err denied` when the view is read-only. `err not_found` when the
folder it would go in is not there. `err bad_path` for a path that is
not one, or a name longer than 56 bytes. `err exists` when the name is
a link that names nothing. `err no_space` when the volume has no room.
`err io` when the name is already a file. The other words are the
filesystem's and are not expected from `mkdir`.

## Examples

```msh
mkdir drafts
(mkdir drafts)?
(mkdir drafts/2026)?
match (mkdir notes) { ok _ => (ls notes); err $e => $e }
```

## Needs

A view of a filesystem that allows writing.

## See also

- [`rm`](rm.md) to remove an empty folder.
- [`ls`](ls.md) and [`tree`](tree.md) to see what is there.
- [`mv`](mv.md) to rename one.
