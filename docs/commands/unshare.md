# unshare

Withdraw a share you offered.

```sig
unshare [name: string]
    -> ok nothing | err (not_found | denied | no_such_user | exists | no_session | refused | no_room | home_elsewhere | bad_name)
```

`unshare` takes back an offer you made with `share`. The filesystem
that serves your home withdraws the view, so every call through it
fails from then on, whoever holds it. The manager forgets the offer
and no longer makes it again when you log in.

A user who had accepted it keeps the name `@NAME` in their shell, but
nothing under it answers.

## Arguments

| Argument | |
|---|---|
| `name` | The name the offer was made under. 1 to 16 characters; anything else stops the line. |

## Answers

`ok` with nothing: the offer is gone.

`err not_found` when you have no offer of that name. Only the owner
can withdraw: an offer made to you is not found. `err no_session`
when this shell has no session manager, and `err denied` when the
manager does not know this shell as a user's session. The other words
are shared with `share` and are not expected here.

## Examples

```msh
unshare notes
(unshare notes)?; shares
shares | where to == bob | get name | map { unshare $it }
```

## Needs

The session manager's channel, which a user's session shell is given.

## See also

- [`share`](share.md) makes an offer.
- [`shares`](shares.md) lists them.
- [`accept-share`](accept-share.md) is the other user's side.
- [Users and sessions](../users.md).
