# hub-rows

The machine notices this program's end of the hub sees.

```sig
hub-rows [since?: int]
    -> list
```

`hub-rows` answers the machine notices live at the hub, oldest first,
each a record `{ seq, source, node, audience, title, body, icon, key,
urgency, at, expires }`: its sequence number, the unit that posted it,
the node it came from (0: this machine; another node's number for a
notice this machine follows from it, stamped by this hub from the
fabric, never by the notice), `everyone` or `admins`, its text, when
it was posted and when it goes by itself (0: it stays, or it goes when
the other node's hub says so), in milliseconds of the machine's clock.
With `since`, only those numbered above it.

On the hub's issuer end (`hubwatch`, which a session manager holds) it
is every notice; on a source's end (`hubpost`), only that unit's own.

## Arguments

| Argument | |
|---|---|
| `since` | A sequence number: only notices after it. |

## Answers

A list of records.

## Examples

```msh
hub-rows | map { $it.source + ": " + $it.title }
hub-rows | where audience == "admins" | len
hub-rows | where node == 2 | map { $it.title }
```

## Needs

The machine's notice hub: `{ tag: hubwatch, unit: noticehub, control:
true }` for every notice, or `{ tag: hubpost, unit: noticehub }` for the
unit's own. Without either the command stops with a message saying so.

## See also

- [`hub-send`](hub-send.md), [`hub-withdraw`](hub-withdraw.md).
- [Notices](../notices.md), the guide.
