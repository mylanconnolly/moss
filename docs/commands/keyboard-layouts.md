# keyboard-layouts

Every keyboard layout the system has, by name and label.

```sig
keyboard-layouts
    -> [{ name: string, label: string }]
```

`keyboard-layouts` asks the seat's keyboard service for the layouts in
its database (`assets/keyboard/layouts.db`, made from the X keyboard
data): a row for each, with its xkb `name` (`us`, `de`, `fr`, `ru`,
`in(deva)` ...) and the `label` the top bar shows for it (`EN`, `DE`,
`РУ`, `हि` ...). A name is what `sessionkeyboard`'s `layouts` and
`keyboard-select` take.

Only a program given the keyboard's control end (`keyboard_control`)
has this command.

## Answers

A table of `{ name, label }`, in the database's order.

## Examples

```msh
keyboard-layouts | where name == "de"
```
