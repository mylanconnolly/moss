# keyboard-seat

Whether the seat's keyboard types, as the display knows it.

```sig
keyboard-seat
    -> record
```

`keyboard-seat` asks the compositor, which reads the seat's keyboard
service, whether the keyboard types now. The compositor is the one
that sees the service stop, and the one that takes it back when init
starts it again; a session's keyboard control end (`keyboard-state`)
named the instance that stopped and does not come back with the new
one, so the top bar draws the layout from here when that end is gone.

Any program with a display has this command.

## Answers

A record: `state` is `"typing"`, `"stopped"` (the keyboard service
does not answer: nothing types until it is started again), or
`"none"` (this display was given no keyboard); `label` is the layout
typing as the secure strip shows it (`"EN"`, `"DE"`, `"RU"`); and
`attached` counts the keyboard services the compositor has read from
(1 from the start, one more each time it took a new one).

## Examples

```msh
(keyboard-seat).state
```
