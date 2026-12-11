# hub-withdraw

Take back a machine notice: the condition it told of has ended.

```sig
hub-withdraw [key: string]
    -> ok int | err string
```

`hub-withdraw` removes this unit's machine notice posted under `key`
from the hub. Every session that listed it drops it within a quarter of
a second, read or not; a session where the user dismissed it already
has nothing to drop. Only the unit's own notices: a key is the unit's
name for its notice, and another unit's under the same key is its own.

## Arguments

| Argument | |
|---|---|
| `key` | The key the notice was posted with. |

## Answers

`ok` with how many were withdrawn: 1, or 0 when this unit had none
under that key. `err` when the hub has gone.

## Examples

```msh
hub-send "Backup running" "Started at 02:00" { key: "backup" }
hub-withdraw "backup"
```

## Needs

The machine's notice hub, `{ tag: hubpost, unit: noticehub }`, as for
[`hub-send`](hub-send.md).

## See also

- [`hub-send`](hub-send.md), [`hub-rows`](hub-rows.md).
- [Notices](../notices.md), the guide.
