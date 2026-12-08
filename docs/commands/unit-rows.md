# unit-rows

The units init supervises, as rows for a list widget.

```sig
unit-rows [sort: string, selected: string]
    -> record
```

`unit-rows` is the Activity app's table. It asks this program's init for
its units, joins them with the app catalog for display names and icons,
and answers the rows in the order asked for, with totals and the facts
of one selected unit beside them.

Every app is listed, running or not. A unit that is not an app is listed
only once it has been up, stopped or restarted. At most 128 units are
read.

CPU figures are rates over the time since the list was last asked of
init, so the command is meant to be called again and again from a view
that ticks. Each call also adds one reading to every unit's history.

## Arguments

| Argument | |
|---|---|
| `sort` | The column to order by: `name`, `state`, `cpu`, `mem`, `threads` or `restarts`. Any other word is `name`. All but `name` put the largest first, with ties by name. |
| `selected` | The name of a unit whose facts are wanted in `have`, `up`, `name` and `window`. `""` for none. |

## Answers

A record. `rows` is a list of `{ id, cells, icon }`: `id` is the unit's
name, `icon` is the app's icon name or `std`, and `cells` holds seven
things in order. The display name. The state: `Running`, `Stopped`,
`Crashed (CODE)` or `Not running`. The CPU load as text such as `1.2%`.
Memory as `used / budget MB`. The number of threads. Restarts as `done /
allowed`, empty when there were none. And the unit's last readings of
CPU, a list of up to 60 ints in thousandths of one core, newest last.
The cost cells are empty for a unit that is not running.

`running` is how many units are up, `mem_kb` the memory they use,
`cpu_pm` their CPU load in thousandths of one core, and `summary` one
line of text saying the same.

`have` says whether the selected unit is in the table and `up` whether
it is running. `name` is its display name, and `window` its app's window
title, or empty.

When init cannot be asked, or the program has no init channel,
`unit-rows` is an error that stops the line.

## Examples

```msh
let t = (unit-rows "cpu" "")
$t.summary
let sel = (unit-rows "name" "terminal")
if ($sel.have and (not $sel.up)) { launch terminal }
(unit-rows "mem" "").rows | map { $it.cells | first 2 }
```

## Needs

Init's channel, which a unit is given with `{ tag: init, self: true }`.
The shells and the desktop's apps have it.

The init reached is the program's own. In a session that is the
session's init, so the command works on the session's units and not the
machine's.

## See also

- [`unit-stop`](unit-stop.md) and [`launch`](launch.md) act on a row.
- [`sys-stats`](sys-stats.md) for the machine as a whole; [`domain-rows`](domain-rows.md) for every domain.
- [`svc`](svc.md) and [`apps`](apps.md) for plain tables of the same things.
- [`gui`](gui.md) for the list widget the rows are made for.
