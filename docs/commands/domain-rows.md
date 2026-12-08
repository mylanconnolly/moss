# domain-rows

Every domain on the machine, as rows for a list widget.

```sig
domain-rows [sort: string]
    -> record
```

`domain-rows` reads the kernel's list of domains and answers it as rows:
the Activity app's System tab. Sorted by name it is a tree, each domain
under the one that started it and indented two spaces a level. Sorted by
anything else it is flat.

CPU figures are rates over the time since the previous call in this
program, so the first call shows zero. At most 256 domains are read.

## Arguments

| Argument | |
|---|---|
| `sort` | The order: `name` for the tree, or `id`, `state`, `cpu`, `mem`, `kobj` or `threads` for a flat list. Any other word is `name`. `id` counts up; the others put the largest first, with ties by name. |

## Answers

A record `{ rows, available, summary }`. `rows` is a list of
`{ id, cells }`: `id` is the domain's number as a string, and `cells`
holds seven strings in order. The name. The number. The state: `Alive`,
`Dying` or `Dead`. The CPU load such as `0.4%`. Memory as `used / budget
MB`. Kernel objects as `used / budget KB`. The number of threads.

`summary` is one line with the number of domains, how many are alive and
the memory in use.

`available` is `false`, with no rows, when the program does not hold
what the command needs or the kernel refuses the list. It is not an
error: the table is simply empty.

## Examples

```msh
let d = (domain-rows "name")
if $d.available { $d.summary } else { "not an administrator's view" }
(domain-rows "mem").rows | first 5 | map { $it.cells | first 1 }
```

## Needs

The `introspect` grant, or a spawner, in a script run by `mshrun`. In a
session, init honours `grant: [introspect]` only for an administrator's
session, so for anyone else `available` is `false`.

At a shell prompt `available` is always `false`: the shell does not hand
its spawner to this command. Use [`ps`](ps.md) there.

## See also

- [`unit-rows`](unit-rows.md) for a session's own units, which needs no grant.
- [`sys-stats`](sys-stats.md) for the machine as a whole.
- [`ps`](ps.md) for the same list as a table at a shell.
