# sessionkeyboard

Set the session's keyboard: its layouts, repeat, Compose key and filters.

```sig
sessionkeyboard [settings?: string]
    -> ok string | err string
```

`sessionkeyboard` tells the seat's keyboard service (keysvc) what this
session types with, from the text of a keyboard settings record (a
user's `conf/keyboard.msh`): the layouts Control-Alt-Space cycles
through, the first typing; how soon and how fast a held key repeats;
which key is the Compose key; and the accessibility filters (sticky
keys, slow keys, bounce keys). The top bar sends it at sign-in. Keys the
record does not say keep what they were.

With no argument the keyboard goes back to the system's settings (the
archive's `conf/keyboard.msh`): what the login screen types with. The
top bar does that as the session ends, and the session manager does it
too for a session that ends without it.

Only a program given the keyboard's control end (`keyboard_control`)
has this command: the session's settings and top bar.

## Arguments

| Argument | |
|---|---|
| `settings` | Optional. The text of a record: `layouts` (a list of xkb names, `keyboard-layouts` lists them), `repeat_delay` and `repeat_interval` (ms), `repeat` (false: none), `compose` (`none`, `rmeta`, `menu` or `caps`), `sticky_keys`, `slow_keys` and `bounce_keys` (ms; 0 is off). Left out, the system's settings apply again. |

## Answers

`ok` with the layouts set, by name, or `system` when reverted.

`err not_data` or `err not_a_record` when the text is not a record;
`err no_layout` when none of the layouts named is one the system has;
`err refused` when the service refused the list.

## Examples

```msh
sessionkeyboard "{ layouts: [us, de], sticky_keys: true }"
sessionkeyboard
```
