# hub-rows

The machine notices this program's end of the hub sees.

```sig
hub-rows [since?: int]
    -> list
```

`hub-rows` answers the machine notices live at the hub, oldest first,
each a record `{ seq, source, audience, title, body, icon, key,
urgency, at, expires }`: its sequence number, the unit that posted it,
`everyone` or `admins`, its text, when it was posted and when it goes
by itself (0: it stays), in milliseconds of the machine's clock. With
`since`, only those numbered above it.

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
```

## Needs

The machine's notice hub: `{ tag: hubwatch, unit: noticehub, control:
true }` for every notice, or `{ tag: hubpost, unit: noticehub }` for the
unit's own. Without either the command stops with a message saying so.

## See also

- [`hub-send`](hub-send.md), [`hub-withdraw`](hub-withdraw.md).
- [Notices](../notices.md), the guide.
