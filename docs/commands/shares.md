# shares

List the shares you offered and the ones offered to you.

```sig
shares
    -> table
```

`shares` asks the session manager for every offer that names you, as
its owner or as the user it was made to, and answers them as a table.

## Arguments

None.

## Answers

A table, one row for each offer:

- `name`: what the offer is called. It is the `NAME` of `accept-share` and
  `unshare`.
- `path`: the path in the owner's home.
- `from`: the user who offered it.
- `to`: the user it was offered to.
- `rw`: `true` when the view can be written.
- `accepted`: `true` once the other user has taken it in their
  current session.

With no offers it is an empty table that still has its six columns.

It is a plain value, not a result. The line fails when this shell has
no session manager, or when the manager does not know this shell as a
user's session.

## Examples

```msh
shares
shares | where accepted == false | get name
shares | where rw == true | select name from to
for s in (shares | where accepted == false) { accept $s.name }
```

## Needs

The session manager's channel, which a user's session shell is given.
A user sees only the offers they made or were made.

## See also

- [`share`](share.md), [`unshare`](unshare.md), [`accept-share`](accept-share.md).
- [`where`](where.md), [`select`](select.md) for what to do with the table.
- [Users and sessions](../users.md).
