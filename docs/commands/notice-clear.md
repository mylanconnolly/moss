# notice-clear

Take this program's notices out of the list.

```sig
notice-clear [which?: int | string]
    -> int
```

`notice-clear` clears one of this program's notices by its id or its
key, or all of them. It answers how many it cleared: 0 when there was
no such notice of this program's. A cleared notice stays in the
history; a wait for its answer ends with `cleared`.

## Arguments

| Argument | |
|---|---|
| `which` | An id, or a key. Left out: every notice of this program's. |

## Answers

How many were cleared.

## Examples

```msh
notice-clear 12
notice-clear "copy"
notice-clear
```

## Needs

`{ tag: notices, unit: noticesvc }` in the unit file.

## See also

- [`notice-list`](notice-list.md).
