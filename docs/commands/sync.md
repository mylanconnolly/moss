# sync

Have everything written so far put on the disk.

```sig
sync
    -> ok nothing | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`sync` asks the filesystem to put every change it has accepted on the
disk, and answers when that is done. Use it before something that
must not lose what was just written.

It speaks to the filesystem of this program's own view. A share that
was accepted is reached through a view of its own and is not asked.

## Arguments

None.

## Answers

`ok` with nothing when the changes are on the disk.

`err io` when the filesystem has no working disk or the write fails.
The other words are the filesystem's and are not expected from `sync`.

## Examples

```msh
sync
(write state.txt done)?; (sync)?
match (sync) { ok _ => "on disk"; err $e => $e }
```

## Needs

A view of a filesystem.

## See also

- [`write`](write.md) and [`save`](save.md), whose changes it makes
  last.
- [`df`](df.md) for the volume's state.
- [How a change reaches the disk](../storage.md#how-a-change-reaches-the-disk).
