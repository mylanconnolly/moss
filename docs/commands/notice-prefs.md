# notice-prefs

The notice service's preferences: do not disturb, and the muted sources.

```sig
notice-prefs
    -> record
```

`notice-prefs` answers `{ quiet, muted }`: whether do not disturb is on,
and the names of the sources whose notices are kept quiet. The service
owns these and keeps them in its own folder of your home
(`state/notices/prefs.msh`); they change only when a program holding
its preferences or control end asks.

## Arguments

None.

## Answers

A record: `quiet`, a bool, and `muted`, a list of unit names.

## Examples

```msh
notice-prefs
notice-prefs | get "muted" | len
```

## Needs

The notice service's preferences end, `{ tag: noticeprefs, unit:
noticesvc, prefs: true }` (Settings holds it), or its control end
(`noticectl`, the top bar's).

## See also

- [`notice-quiet`](notice-quiet.md), [`notice-mute`](notice-mute.md), [`notice-sources`](notice-sources.md).
- [Notices](../notices.md).
