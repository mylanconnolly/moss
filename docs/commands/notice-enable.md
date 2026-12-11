# notice-enable

Switch a notice set for later on or off, keeping it.

```sig
notice-enable [id: int, state?: bool | string]
    -> ok bool | err string
```

`notice-enable` switches one notice waiting for its time off (it waits,
and does not appear) or on again, as an alarm clock's alarms are. A
repeat switched on goes on from its next time after now; a one-off
whose time passed while it was off appears at once. A program that
posts switches its own; the control end any one.

## Arguments

| Argument | |
|---|---|
| `id` | Its number. |
| `state` | Optional. `on` or `true` (the default), `off` or `false`. |

## Answers

`ok` with the state asked for. `err` when there is no such notice
waiting, or not this program's.

## Examples

```msh
notice-enable 4 off
notice-enable 4
```

## Needs

The session's notice service: a poster's end (`notices`) or the control
end (`noticectl`).

## See also

- [`notice-scheduled`](notice-scheduled.md), [`notice-cancel`](notice-cancel.md).
