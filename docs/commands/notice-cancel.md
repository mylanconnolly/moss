# notice-cancel

Take back a notice set for later, before it appears.

```sig
notice-cancel [which: int | string]
    -> int
```

`notice-cancel` asks the session's notice service to drop one notice
waiting for its time: by its number, or by the key this program gave
it. A program that posts can cancel only its own; the control end any
one. It answers how many it dropped (0 when there was none such). A
notice that has already appeared is not affected: clear that with
[`notice-clear`](notice-clear.md).

## Arguments

| Argument | |
|---|---|
| `which` | The number [`notice-at`](notice-at.md) or [`notice-in`](notice-in.md) answered, or its key. |

## Examples

```msh
let id = (notice-in 10m "Tea is ready")?
notice-cancel $id
notice-cancel "pomodoro"
```

## Needs

The session's notice service: a poster's end (`notices`) or the control
end (`noticectl`).

## See also

- [`notice-scheduled`](notice-scheduled.md), [`notice-enable`](notice-enable.md).
