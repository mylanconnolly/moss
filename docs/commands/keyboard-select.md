# keyboard-select

Type with another of the session's layouts.

```sig
keyboard-select [layout: any]
    -> bool
```

`keyboard-select` makes one of the session's layouts the one typing, as
Control-Alt-Space does by turns: the top bar's keyboard menu sends it.
The compositor's secure strip and the top bar's indicator follow.

Only a program given the keyboard's control end (`keyboard_control`)
has this command.

## Arguments

| Argument | |
|---|---|
| `layout` | The layout's xkb name (`de`), or its place in the session's list (from 0). |

## Answers

`true` when it is typing now; `false` when the session has no such
layout.

## Examples

```msh
keyboard-select "ru"
```
