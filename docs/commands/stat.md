# stat

Describe one file, folder or link.

```sig
stat [path: string]
    -> ok { name: string, type: file | dir | symlink, size: int, mtime: int } | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`stat` answers one row of what [`ls`](ls.md) lists: the entry's
`name`, its `type`, its `size` in bytes and `mtime`, when it was last
changed, in seconds since the start of 1970.

A link is not followed: `stat` of a link describes the link, with
`type` `symlink`. The `name` is the last part of the path as it was
typed.

## Arguments

| Argument | |
|---|---|
| `path` | The entry to describe, counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |

## Answers

`ok` with the record.

`err not_found` when nothing has that path. `err bad_path` for a path
that is not one: a leading `/`, a `.` or `..` part, or more than 256
bytes. The other words are the filesystem's and are not expected from
`stat`.

## Examples

```msh
stat notes.txt
(stat notes.txt)? | get size
match (stat drafts) { ok $e => $e.type == dir; err _ => false }
```

## Needs

A view of a filesystem. It can describe what is inside that view and
nothing outside it.

## See also

- [`ls`](ls.md) for every entry of a folder.
- [`readlink`](readlink.md) for what a link names.
- [`df`](df.md) for the volume and not one entry.
