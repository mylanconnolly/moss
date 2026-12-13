# passwd

Change your own passphrase.

```sig
passwd [old: string, new: string]
    -> ok nothing | err (denied | not_found | exists | bad_name | signed_in | last_admin | yourself | home_elsewhere | no_session | refused)
```

`passwd` asks the session manager to change the passphrase of the
user this session belongs to. The manager proves `old` the way a
login does, then seals the same identity again under `new`. The home
opens as before, because its key comes from the identity and not from
the passphrase.

A line that begins with `passwd` is not kept in the shell's history.
A wrong `old` is answered after a pause of two seconds.

## Arguments

| Argument | |
|---|---|
| `old` | The passphrase as it is now. 1 to 256 bytes. |
| `new` | The passphrase to change to. 1 to 256 bytes. |

A passphrase outside those lengths is an answer, not a stop: an `old`
of another length is `err denied`, as a wrong one is, and a `new` of
another length is `err refused`.

## Answers

`ok` with nothing: the next login takes `new`.

`err denied` when `old` is not the passphrase, or when the manager
does not know this shell as a user's session. `err refused` when the
new record could not be made or written. `err no_session` when this
shell has no session manager. The other words are shared with `share`
and are not expected here.

## Examples

```msh
passwd "old words" "new words"
match (passwd $old $new) { ok _ => "changed"; err denied => "not changed"; err $e => $e }
```

## Needs

The session manager's channel, which a user's session shell is given.
It changes only the passphrase of the session's own user. The
system's shell has no session of its own and cannot use it.

## See also

- [`login`](login.md) and [`enroll`](enroll.md) for how an account is opened and made.
- [Users and sessions](../users.md#changing-a-passphrase).
