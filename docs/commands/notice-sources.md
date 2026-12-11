# notice-sources

The programs the notice service knows, and how many notices each has.

```sig
notice-sources
    -> list
```

Every unit the session introduced to the service to post, every name
in the list or its history, and every muted name, once each, as
`{ name, muted, live, unread }`: no notice's title or body. Settings
draws its list of applications from it.

## Arguments

None.

## Answers

A list of records: `name` (a unit's name), `muted` (a bool), `live` and
`unread` (ints).

## Examples

```msh
notice-sources | where live > 0 | map { $it.name }
```

## Needs

`{ tag: noticeprefs, unit: noticesvc, prefs: true }`, or the control
end.

## See also

- [`notice-mute`](notice-mute.md), [`notice-prefs`](notice-prefs.md).
