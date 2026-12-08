# rm

Remove a file, a link or an empty folder.

```sig
rm [path: string]
    -> ok nothing | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`rm` removes one entry. A folder is removed only when it is empty:
there is no form that removes a folder and what is under it. A link
is removed itself, and what it names is left alone.

## Arguments

| Argument | |
|---|---|
| `path` | The entry to remove, counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |

## Answers

`ok` with nothing when the entry is gone.

`err not_found` when nothing has that path. `err not_empty` for a
folder that still holds something. `err denied` when the view is
read-only. `err bad_path` for a path that is not one. The other words
are the filesystem's and are not expected from `rm`.

## Examples

```msh
rm old.txt
(rm drafts/one.txt)?
match (rm drafts) { ok _ => "gone"; err $e => $e }
```

## Needs

A view of a filesystem that allows writing. It can remove what is
inside that view and nothing outside it.

## See also

- [`mv`](mv.md) to move an entry and not remove it.
- [`ls`](ls.md) to see what a folder still holds.
- [`mkdir`](mkdir.md).
