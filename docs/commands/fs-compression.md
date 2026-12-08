# fs-compression

Show or set how the volume compresses new writes.

```sig
fs-compression [to?: normal | fast | off]
    -> ok (normal | fast | off) | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

With no argument, `fs-compression` answers the volume's setting:
`normal`, `fast` or `off`. With one, it sets it and answers the
setting that now holds.

The setting is the whole volume's and applies to what is written from
then on. What is already stored stays as it is, and the command
prints a line saying so when it sets. [`recompress`](recompress.md)
stores a file or a tree again under the present setting. The new
setting is on the disk before the command answers.

## Arguments

| Argument | |
|---|---|
| `to` | Optional. The setting to change to: `normal`, `fast` or `off`. Left out, nothing changes and the present setting is the answer. |

## Answers

`ok` with the setting as a word.

`err denied` when setting through a view that is read-only or shows
only part of the volume. `err io` when the filesystem has no working
disk. The other words are the filesystem's and are not expected from
`fs-compression`.

If the filesystem does not answer when asked for the setting, the
line stops with an error.

## Examples

```msh
fs-compression
(fs-compression fast)?
match (fs-compression off) { ok $now => $now; err $e => $e }
(fs-compression normal)?; (recompress photos)?
```

## Needs

To read the setting, a view of a filesystem. To set it, a view of the
whole volume that allows writing. A view of one folder cannot change
it.

## See also

- [`recompress`](recompress.md) to apply the setting to what is
  already stored.
- [`df`](df.md) shows the setting with the volume's size.
- [Compression and encryption](../storage.md#compression-and-encryption).
