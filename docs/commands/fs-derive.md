# fs-derive

Narrow this program's view to one folder.

```sig
fs-derive [path: string, ro?: bool]
    -> bool
```

`fs-derive` asks the filesystem for a new view that shows only one
folder of the present view, and makes it the view every file command
uses from then on. Paths are then counted from that folder, and what
is outside it cannot be named. With `ro` true the new view also
forbids writing.

Views stack: a derived view can be narrowed again, up to 6 deep.
[`fs-leave`](fs-leave.md) withdraws the newest and goes back to the
one before.

## Arguments

| Argument | |
|---|---|
| `path` | The folder to narrow to, counted from the top of the present view. |
| `ro` | Optional. `true` makes the new view read-only. Left out, it allows what the present view allows. |

## Answers

`true` when the view was narrowed. `false` when the filesystem would
not give the view, and the present view stays.

The line stops with an error, and nothing is answered, when this
program cannot scope views, when it was given no view, or when 6
views are already stacked.

## Examples

```msh
fs-derive drafts
fs-derive shared true
match (fs-derive $path true) { true => "locked"; _ => "refused" }
```

## Needs

A view of a filesystem, in a program that can scope views: a script
run by the system's script runner. An interactive shell cannot, and
stops the line with `fs-derive: this program cannot scope views`. A
derived view never allows more than the view it came from.

## See also

- [`fs-leave`](fs-leave.md) to go back.
- [`fs-derived`](fs-derived.md) for how many views are stacked.
- [What a view is](../filesystem.md#what-a-view-is).
