# notice-unmute

Let a muted source's notices show again.

```sig
notice-unmute [source: string]
    -> ok bool | err string
```

Its notices from now on banner and count as unread again. What it
posted while muted does not banner after the fact.

## Arguments

| Argument | |
|---|---|
| `source` | A unit's name. |

## Answers

`ok true` when it was muted, `ok false` when it was not, or `err`.

## Examples

```msh
notice-unmute "calendar"
notice-prefs | get "muted" | each { notice-unmute $it }
```

## Needs

`{ tag: noticeprefs, unit: noticesvc, prefs: true }`, or the control
end.

## See also

- [`notice-mute`](notice-mute.md).
