# ln

Make a symbolic link.

```sig
ln [path: string, target: string]
    -> ok nothing | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`ln` makes a link at `path` that names `target`. The target is kept
as it was typed and is read from the folder the link is in, not from
the top of the view. It need not exist.

The order is the link first and what it names second.

## Arguments

| Argument | |
|---|---|
| `path` | Where the link goes, counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |
| `target` | What the link names: a path counted from the folder the link is in. It cannot be empty, begin with `/` or be longer than 200 bytes. |

## Answers

`ok` with nothing when the link is there.

`err exists` when something already has that path. `err bad_path` for
a target that is not allowed, a path that is not one, or a name longer
than 56 bytes. `err denied` when the view is read-only. `err
not_found` when the folder the link would go in is not there. `err
no_space` when the volume has no room. The other words are the
filesystem's and are not expected from `ln`.

## Examples

```msh
ln latest.txt reports/december.txt
(ln current drafts)?
match (ln today.txt notes.txt) { ok _ => (readlink today.txt); err $e => $e }
```

## Needs

A view of a filesystem that allows writing. A link cannot lead out of
the view: its target is held to the same rules as any path.

## See also

- [`readlink`](readlink.md) for what a link names.
- [`stat`](stat.md) describes the link itself.
- [`rm`](rm.md) removes the link and leaves what it names.
