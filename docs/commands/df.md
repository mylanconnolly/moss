# df

Say how full the volume is and how it is kept.

```sig
df
    -> { free: int, total: int, free_kb: int, total_kb: int, encrypted: bool, read_only: bool, compression: normal | fast | off }
```

`df` answers one record about the volume this program's view is on:
`free` and `total`, its free and whole size in bytes (what
[`fmt-size`](fmt-size.md) takes); `free_kb` and `total_kb`, the same
in units of 1024 bytes; `encrypted`, whether the volume is; `read_only`, whether this
view forbids writing; and `compression`, the volume's setting for
what is written.

The sizes are the whole volume's, whatever part of it the view
shows. A share that was accepted is not counted.

## Arguments

None.

## Answers

The record itself, not a result. If the filesystem does not answer,
for one that has no working disk, the line stops with
`df: the filesystem did not answer`.

## Examples

```msh
df
df | get free_kb
(df).read_only
(df).free_kb * 100 / (df).total_kb
```

## Needs

A view of a filesystem. It says nothing of volumes the program has no
view of.

## See also

- [`fs-compression`](fs-compression.md) to read or change the
  compression setting.
- [`ls`](ls.md) and [`stat`](stat.md) for the sizes of entries.
- [Storage](../storage.md).
