# hub-export

What this machine shares with the nodes that follow it.

```sig
hub-export [mode?: string]
    -> ok string | err string
```

`hub-export` sets, or with no argument says, what this machine's hub
offers the nodes that follow it: `everyone` (the default: the notices
for everyone, never those for administrators), `admins` (those for
administrators too) or `off` (nothing). It answers the mode in force.

A change holds at once for every node that follows: with `off`, each is
refused at its next look and drops this machine's notices; with
`everyone` again, each reads them afresh. A notice this machine took
from a third node is never offered on: the node a notice names is
stamped by the node that reads it, from the fabric, and could not be
for one passed along. The setting is the link service's own, kept in
`state/hublink/`.

## Arguments

| Argument | |
|---|---|
| `mode` | `off`, `everyone` or `admins`; none to only ask. |

## Answers

`ok` with the mode in force, or `err` with why not.

## Examples

```msh
hub-export
hub-export off
hub-export admins
```

## Needs

The machine's init, as for [`hub-follow`](hub-follow.md).

## See also

- [`hub-follow`](hub-follow.md), [`hub-follows`](hub-follows.md).
- [Notices](../notices.md), "Other machines' notices".
