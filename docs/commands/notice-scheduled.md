# notice-scheduled

The notices waiting for their time.

```sig
notice-scheduled
    -> list
```

`notice-scheduled` asks the session's notice service what is set to
appear later, the soonest first (those switched off last). A program
that posts sees its own; the control end (the top bar's) sees every
one, each with the program that set it.

## Answers

A list of records, one each:

| Field | |
|---|---|
| `id` | Its number. |
| `title`, `body`, `icon`, `key`, `urgency` | As it was set. |
| `how` | `at` (a time of day) or `in` (a wait). |
| `repeat` | `none`, `daily`, `weekdays` or `weekly`. |
| `date`, `time` | For `at`: the date (`2026-12-24`) and time of day (`07:00`) it is next due, where you are. Empty for `in`. |
| `due` | When it is next due, in Unix seconds (for [`fmt-time`](fmt-time.md)'s `at`). |
| `left` | Seconds until then. |
| `snooze`, `dismiss`, `alarm`, `enabled` | Its options. |
| `sender` | On the control end only: the program that set it. |

## Examples

```msh
notice-scheduled | map { $it.time + " " + $it.title }
(notice-scheduled | filter { $it.key == "timer" } | first).left
```

## Needs

The session's notice service: a poster's end (`notices`) for this
program's own, or the control end (`noticectl`) for every one. Without
either the command stops with a message saying so.

## See also

- [`notice-at`](notice-at.md), [`notice-in`](notice-in.md).
- [`notice-cancel`](notice-cancel.md), [`notice-enable`](notice-enable.md).
