# fs-leave

Give up the newest narrowed view and go back one.

```sig
fs-leave
    -> bool
```

`fs-leave` undoes the last [`fs-derive`](fs-derive.md) that is still
in force. The narrowed view is withdrawn at the filesystem, and the
view before it is again the one every file command uses.

## Arguments

None.

## Answers

`true` when a view was given up. `false` when none was stacked, and
nothing changes.

The line stops with an error when this program cannot scope views.

## Examples

```msh
fs-leave
fs-derive drafts true; ls; fs-leave
match (fs-leave) { true => "back"; _ => "already at the top" }
```

## Needs

A program that can scope views: a script run by the system's script
runner. An interactive shell cannot, and stops the line with
`fs-leave: this program cannot scope views`. It cannot give up the
view the program was started with.

## See also

- [`fs-derive`](fs-derive.md) to narrow the view.
- [`fs-derived`](fs-derived.md) for how many views are stacked.
- [What a view is](../filesystem.md#what-a-view-is).
