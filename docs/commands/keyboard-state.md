# keyboard-state

What the keyboard types with now.

```sig
keyboard-state
    -> { layouts: [string], labels: [string], active: int, label: string, sticky: bool, slow: bool, bounce: bool, repeat: bool, latched: string, locked: string }
```

`keyboard-state` asks the seat's keyboard service which layouts the
session has, in their order, which of them types now, and what the
accessibility filters are doing: the top bar's indicator draws from it.
It fails when the keyboard service does not answer: then the keyboard
is stopped, and the top bar says so.

Only a program given the keyboard's control end (`keyboard_control`)
has this command.

## Answers

A record: `layouts` (the names, in order) and `labels`; `active` (the
place of the one typing) and its `label`; `sticky`, `slow`, `bounce`
and `repeat` (whether each is on); `latched` and `locked`, the
modifiers sticky keys holds for the next key or until tapped again
(`"shift"`, `"ctrl alt"`, or empty).

## Examples

```msh
(keyboard-state).label
```
