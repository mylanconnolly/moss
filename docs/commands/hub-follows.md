# hub-follows

The nodes this machine follows, how each is doing, and what it exports.

```sig
hub-follows
    -> record
```

`hub-follows` answers `{ node, export, follows }`: this machine's node
number, what it exports to the nodes that follow it (`off`, `everyone`
or `admins`, as [`hub-export`](hub-export.md) set it), and one record
per followed node: `{ node, audience, critical, state, nonce, serial,
live, error }`.

| Field | |
|---|---|
| `audience`, `critical` | How it is followed ([`hub-follow`](hub-follow.md)'s options). |
| `state` | `connecting` (not looked at yet), `connected`, `unreachable` (the fabric could not reach its hub, or the link dropped; tried again every two seconds) or `refused` (that node shares nothing). |
| `nonce`, `serial` | The cursor: which start of that node's hub the notices here are from, and its change count read up to. Kept by this machine's hub beside the notices, so a dropped link or a restart of the link service goes on from it, with nothing twice and nothing lost. |
| `live` | How many of that node's notices it showed at the last look. |
| `error` | What last went wrong, in words, or empty. |

## Answers

The record.

## Examples

```msh
hub-follows
(hub-follows).follows | where state != "connected" | map { $it.node }
```

## Needs

The machine's init, as for [`hub-follow`](hub-follow.md). The command
stops with a message if the link service cannot be reached.

## See also

- [`hub-follow`](hub-follow.md), [`hub-unfollow`](hub-unfollow.md),
  [`hub-export`](hub-export.md).
- [Notices](../notices.md), the guide.
