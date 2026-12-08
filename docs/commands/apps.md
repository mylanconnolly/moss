# apps

List the session's applications.

```sig
apps
    -> list
```

`apps` asks the session for its catalog of applications and answers
with one record for each. The dock builds itself from it.

## Arguments

None.

## Answers

A list of records:

- `title`: the application's name.
- `description`: a line about it.
- `icon`: the name of its icon.
- `unit`: the unit that runs it, which is what `launch` takes.
- `window`: the title of its window, which is what `toggle-window`
  and `restore-window` take.
- `running`: `true` when it is running now.
- `dock`: `true` when it belongs on the dock.

When the session does not answer, or the program holds no channel to
it, the line stops with `apps: session catalog unavailable`.

## Examples

```msh
let all = (apps)
(apps) | where dock
(apps) | where running | get title
($all | where dock) + ($all | where running | where dock == false)
```

## Needs

A display (`display` in a unit's `give`): without one the command
does not exist. The catalog comes over the program's channel to the
session that started it (`init`), so the list is that session's
applications. The serial system shell does not have it.

## See also

- [`launch`](launch.md) to start one by its `unit`.
- [`toggle-window`](toggle-window.md) and [`restore-window`](restore-window.md) to reach one by its `window`.
- [The desktop](../desktop.md).
