# recompress

Store a file or a tree again under the present compression.

```sig
recompress [path: string]
    -> ok { files: int, kb: int } | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`recompress` has the filesystem store again every file at or under a
path, so that each is kept the way the volume's present
[`fs-compression`](fs-compression.md) setting says. The contents do
not change.

A folder is walked to the bottom, up to 16 folders deep. Links are
left alone: what a link names is reached by its own path. The first
file that is refused stops the walk, and files already done stay
done.

## Arguments

| Argument | |
|---|---|
| `path` | The file, or the folder whose files, to store again. Counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |

## Answers

`ok` with a record: `files`, how many files were stored again, and
`kb`, how much they hold together in units of 1024 bytes.

`err not_found` when nothing has that path. `err denied` when the view
is read-only. `err bad_path` for a path that is not one, a share that
was not accepted, or a tree more than 16 folders deep. `err no_space`
when the volume has no room. An `err` does not say how many files were
done before it. The other words are the filesystem's and are not
expected from `recompress`.

## Examples

```msh
recompress photos
(recompress archive.bin)? | get kb
(fs-compression fast)?; (recompress logs)?
match (recompress drafts) { ok $done => $done.files; err $e => $e }
```

## Needs

A view of a filesystem that allows writing. It can store again what
is inside that view and nothing outside it.

## See also

- [`fs-compression`](fs-compression.md) for the setting it applies.
- [`df`](df.md) to see the free space before and after.
- [Compression and encryption](../storage.md#compression-and-encryption).
