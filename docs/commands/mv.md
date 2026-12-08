# mv

Rename or move a file, a link or a folder.

```sig
mv [from: string, to: string]
    -> ok nothing | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`mv` gives an entry a new path. If something already has the new
path it is replaced, unless it is a folder that is not empty. Both
paths are spelled out in full: `mv a.txt drafts` renames `a.txt` to
`drafts`, it does not put it inside.

A file or a link can move to another folder. A folder can only be
renamed where it is. Both paths must be in the same filesystem: a
move between the home and a share, or between two shares, stops the
line with an error and is not a result.

## Arguments

| Argument | |
|---|---|
| `from` | The entry to move, counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |
| `to` | Its new path, in the same filesystem as `from`. The folder it goes in must exist. |

## Answers

`ok` with nothing when the entry has its new path. Moving an entry
onto itself is `ok`.

`err not_found` when `from` is not there, or the folder `to` goes in
is not. `err denied` when the view is read-only, or a folder would
move to another folder. `err not_empty` when `to` is a folder that
holds something. `err bad_path` for a path that is not one, or a name
longer than 56 bytes. `err no_space` when the volume has no room.
The other words are the filesystem's and are not expected from `mv`.

## Examples

```msh
mv draft.txt final.txt
(mv notes.txt archive/notes.txt)?
match (mv drafts old-drafts) { ok _ => "renamed"; err $e => $e }
```

## Needs

A view of a filesystem that allows writing, holding both paths.

## See also

- [`rm`](rm.md) to remove an entry.
- [`ln`](ln.md) for a second name that leaves the first in place.
- [`mkdir`](mkdir.md) for the folder to move into.
