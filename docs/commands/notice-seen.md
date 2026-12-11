# notice-seen

Mark notices read.

```sig
notice-seen [id?: int]
    -> int
```

`notice-seen` marks one notice, or every one in the list, read: what the
top bar does when the list is opened. The unread count
([`notice-changes`](notice-changes.md)) goes down by as many.

## Arguments

| Argument | |
|---|---|
| `id` | A notice's id. Left out: every notice. |

## Answers

How many were not read before.

## Examples

```msh
notice-seen
notice-seen 7
```

## Needs

`{ tag: noticectl, unit: noticesvc, control: true }`. Asked on the
preferences end (`noticeprefs`) it is refused.
