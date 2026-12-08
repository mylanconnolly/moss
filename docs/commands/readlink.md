# readlink

Say what a symbolic link names.

```sig
readlink [path: string]
    -> ok string | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`readlink` answers the target of a link, as it was given to
[`ln`](ln.md). It does not follow the link or check that the target
exists.

## Arguments

| Argument | |
|---|---|
| `path` | The link, counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |

## Answers

`ok` with the target as a string.

`err not_found` when nothing has that path. `err bad_path` when the
path is a file or a folder and not a link, or is not a path at all.
The other words are the filesystem's and are not expected from
`readlink`.

## Examples

```msh
readlink latest.txt
(readlink current)? | cat
ls | where type == symlink | get name | map { readlink $it }
match (readlink notes.txt) { ok $to => $to; err _ => "not a link" }
```

## Needs

A view of a filesystem.

## See also

- [`ln`](ln.md) to make a link.
- [`stat`](stat.md) to tell a link from a file.
