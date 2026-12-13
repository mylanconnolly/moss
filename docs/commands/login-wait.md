# login-wait

Wait for a session that login-start opened to end.

```sig
login-wait [session: record]
    -> any
```

`login-wait` is the second half of [`login`](login.md). It takes the
record [`login-start`](login-start.md) answered and waits until that
session has ended: the user signed out, or the session stopped. The
session manager then takes the session down.

Nothing secret crosses: only the session's number.

## Arguments

| Argument | |
|---|---|
| `session` | The record `login-start` answered, `{ who, session }`. |

## Answers

A result. `ok` holds a record with one field, `who`, the name that
signed in. It comes when the session is over.

`err gone` when the manager has no such session (it has already ended
and been taken down, or was never opened). `err busy` when someone
else is already waiting for a session. Both are strings.

The line fails when the record is not one `login-start` answered, or
when the session manager does not answer.

## Examples

```msh
login-wait $s
match (login-start $user $pass) { ok $s => (login-wait $s); err $e => (log ("sign-in refused: " + $e)) }
match (login-wait $form.session) { ok $s => (log ("session ended who=" + $s.who)); err $e => (log $e) }
```

## Needs

The session manager's own channel, given by a unit file as
`{ tag: sess, unit: ... }`, as for `login`. A shell does not have this
command.

## See also

- [`login-start`](login-start.md) opens the session.
- [`login`](login.md) is both halves in one.
