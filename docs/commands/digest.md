# digest

Say how large a file is and what its SHA-256 is.

```sig
digest [path: string]
    -> ok { size: int, sha256: string } | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`digest` reads a file from its first byte to its last, a piece at a
time, whatever the bytes are and however large it is, and answers its
`size` in bytes and its SHA-256 as 64 lower-case hex digits. It holds
no more than one piece at once, so it is how a script checks a file it
cannot read as text: a download against the digest its site publishes,
a copy against its original. A link is followed to what it names.

## Arguments

| Argument | |
|---|---|
| `path` | The file to read, counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |

## Answers

`ok` with the record.

`err not_found` when there is no such file. `err denied` when the path
is a folder. `err bad_path` for a path that is not one: a leading `/`,
a `.` or `..` part, or more than 256 bytes. `err io` when a read fails
part way. The other words are the filesystem's and are not expected
from `digest`.

## Examples

```msh
digest moss-installer.img
(digest photo.jpg)? | get sha256
match (digest a.bin) { ok $d => $d.size; err _ => -1 }
```

## Needs

A view of a filesystem. It reads what is inside that view and nothing
outside it.

## See also

- [`stat`](stat.md) for a file's size without reading it.
- [`cat`](cat.md) for a file's text.
- [`update-digest`](update-digest.md), the update service's own
  reading of a file it is about to apply.
