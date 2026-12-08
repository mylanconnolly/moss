# accept

Take a share another user offered and mount it as @NAME.

```sig
accept [name: string]
    -> ok nothing | err (not_found | denied | no_such_user | exists | no_session | refused | no_room | home_elsewhere)
```

`accept` asks the session manager for the view another user offered
you under `name`. The view comes back to this shell, which mounts it:
from then on a path beginning `@NAME/` is inside the share, for `ls`,
`cat`, `write` and the other file commands. Whether you can write
there is what the owner chose when sharing.

A shell holds at most 8 mounts. A mount lasts for this shell: an offer
is accepted once per session, and again at the next one. If a mount of
the same name is already held it is dropped before the manager is
asked, which is how a share that was withdrawn and offered again is
taken a second time.

## Arguments

| Argument | |
|---|---|
| `name` | The name the offer was made under, as `shares` shows it. 1 to 16 characters; anything else stops the line. |

## Answers

`ok` with nothing, and the mount is there.

`err not_found` when nobody offered you a share of that name.
`err exists` when you already accepted it in this session.
`err no_room` when all 8 mounts are in use. `err no_session` when
this shell has no session manager, and `err denied` when the manager
does not know this shell as a user's session. The other words are
shared with `share` and are not expected here.

## Examples

```msh
shares | where accepted == false | get name
accept notes
(accept notes)?; ls @notes
match (accept notes) { ok _ => (cat @notes/todo.txt); err $e => $e }
```

## Needs

The session manager's channel, which a user's session shell is given.
The system's shell has none and answers `err no_session`.

In a shell that was also given a network view, `accept` is the
network's command (take a connection from a listener) and this one is
not reached.

## See also

- [`shares`](shares.md) lists the offers made to you.
- [`share`](share.md) and [`unshare`](unshare.md) for the owner's side.
- [`ls`](ls.md), [`cat`](cat.md) for what to do with `@NAME/`.
- [Users and sessions](../users.md).
