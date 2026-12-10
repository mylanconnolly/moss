# share

Offer another user a view of a folder or file in your home.

```sig
share [path: string, name: string, user: string, mode?: rw]
    -> ok nothing | err (not_found | denied | no_such_user | exists | no_session | refused | no_room | home_elsewhere | bad_name)
```

`share` makes a view of `path`, hands it to the session manager, and
has it offered to `user` under `name`. The other user sees the offer
with `shares`, takes it with `accept-share`, and reaches it as `@NAME/`.
They get that path and what is under it, and nothing else of your
home.

An offer stands. The manager writes it down and offers it again each
time you log in, until you `unshare` it.

## Arguments

| Argument | |
|---|---|
| `path` | What to share, in your own home. At most 64 characters. A path beginning `@` is refused: a share cannot be shared on. |
| `name` | What the offer is called. 1 to 16 characters: lowercase letters, digits, `-` and `_`. |
| `user` | The user it is offered to. |
| `mode` | The word `rw` to let them write. Left out, the view is read-only. |

A path, name or user that is too long stops the line.

## Answers

`ok` with nothing: the offer is made.

`err not_found` when there is no such path in your home.
`err no_such_user` when the user has no account here, and also when
`name` has characters a name may not have. `err exists` when you
already have an offer called `name`. `err refused` when the manager
can hold no more offers. `err no_session` when this shell has no
session manager, and `err denied` when the manager does not know this
shell as a user's session.

## Examples

```msh
share notes notes bob
share projects/site site bob rw
(share notes notes bob)?; shares
match (share notes notes carol) { ok _ => "offered"; err no_such_user => "no carol here"; err $e => $e }
```

## Needs

The session manager's channel, which a user's session shell is given,
and a home to share from. The system's shell has no session and
cannot share.

## See also

- [`shares`](shares.md) lists your offers and the offers to you.
- [`unshare`](unshare.md) withdraws one.
- [`accept-share`](accept-share.md) is the other user's side.
- [Users and sessions](../users.md).
