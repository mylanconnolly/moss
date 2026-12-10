# unit-grants

Say what each program of this session was granted and given.

```sig
unit-grants
    -> list
```

`unit-grants` asks this program's init what it handed each of its
units when it made them. A program in moss can reach what it was
handed and nothing else, so this is the whole of what each can
reach. It is what the **Permissions** application shows in words.

The init that answers is the one this program was started by: in a
session, the session's own, which knows the session's applications
and services.

## Arguments

None.

## Answers

A list, one record to a unit:

| Field | |
|---|---|
| `unit` | The unit's name. |
| `app` | Its name as an application, or empty for a service. |
| `grants` | What the kernel was asked to grant it: `log`, `spawner`, `bootfs`, `introspect`, `clock`, `hypervisor`. |
| `gives` | What it was given, a list of `{ tag, by, of, ro, held }`. |

In a give, `tag` is the name the program knows the thing by
(`view`, `net`, `display`). `by` is how it came: `session` (handed
on from what the session holds), `unit` (a channel to another unit),
`fs` (a view of a folder), `init` (this init's own channel), `net`
(a view of the network), or another kind by its name. `of` is which:
the session's capability, the unit, the folder. `ro` is `true` for a
view that cannot write. `held` is `false` when the unit file asked
for something this session did not have to give (a capability only
an administrator's session holds, for one).

The line stops in a program that was handed no init.

## Examples

```msh
unit-grants | filter { $it.app != "" } | map { $it.app }
unit-grants | filter { ($it.gives | any { $it.tag == "net" and $it.held }) } | map { $it.unit }
```

## Needs

The program's init (`{ tag: init, self: true }` in its unit file).

## See also

- The **Permissions** application.
