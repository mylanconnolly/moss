# notice-rows

Every notice in the session's list: what the top bar draws.

```sig
notice-rows
    -> list
```

`notice-rows` answers every live notice of the session, newest first,
whoever posted it, as the records [`notice-list`](notice-list.md)
describes, and two fields more, the service's word on each: `banner`,
whether it may show as a banner now (its urgency, do not disturb and
the muted sources decide; the bar does not decide again), and `muted`,
whether its source is muted. A notice's buttons are there only while
the program that posted it is running: nobody else would hear the
answer.

## Arguments

None.

## Answers

A list of records.

## Examples

```msh
notice-rows | where read == false | len
notice-rows | map { $it.origin.name + ": " + $it.title }
```

## Needs

The notice service's control end, `{ tag: noticectl, unit: noticesvc,
control: true }`. No application is given it; the top bar is. Asked on
the preferences end (`noticeprefs`, Settings') it is refused: that end
reads no notice's text.

## See also

- [`notice-changes`](notice-changes.md), to know when to ask again.
- [`notice-seen`](notice-seen.md), [`notice-dismiss`](notice-dismiss.md), [`notice-press`](notice-press.md).
