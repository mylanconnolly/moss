# notice-mute

Keep one source's notices quiet.

```sig
notice-mute [source: string]
    -> ok bool | err string
```

A muted source's notices are still taken and kept in the list, but
they never show as a banner (unless critical) and the bell does not
count them as unread. The program is not told: a question it asks with
[`notice-ask`](notice-ask.md) still waits for an answer from the list.
A source is named by its unit's name, as [`notice-sources`](notice-sources.md)
lists it. At most 64 sources are muted at once.

## Arguments

| Argument | |
|---|---|
| `source` | A unit's name, such as `terminal`. |

## Answers

`ok true` when it was not muted before, `ok false` when it already was,
or `err` (a name that is not one, 64 muted already).

## Examples

```msh
notice-mute "calendar"
```

## Needs

`{ tag: noticeprefs, unit: noticesvc, prefs: true }`, or the control
end.

## See also

- [`notice-unmute`](notice-unmute.md), [`notice-sources`](notice-sources.md).
