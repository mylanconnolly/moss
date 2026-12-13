# login

Sign a user in and run their session until it ends.

```sig
login [name: string, pass: string]
    -> any
```

`login` hands a name and a passphrase to the session manager. If they
are right, the manager opens a session for that user: a domain of its
own, under the user's budgets, with a view of their home. `login`
then waits. It answers only when the session has ended.

`login` is two halves, and each is a command of its own:
[`login-start`](login-start.md) answers once the session is open,
and [`login-wait`](login-wait.md) waits for it to end. A sign-in form
uses the halves, so it can say "Checking…" while the passphrase is
checked and close only as the session begins.

Only the name and the passphrase cross to the manager, and the buffer
they cross in is wiped afterwards. The script never sees a key.

If the script holds a console, the first `login` hands it to the
session, which runs a shell on it. A console is handed over once.

## Arguments

| Argument | |
|---|---|
| `name` | The user's name. 1 to 16 bytes. |
| `pass` | The passphrase. 1 to 256 bytes. |

Both must be strings. A name or a passphrase of another length is
answered `err denied`, as a wrong one is: no account has it, and a
login screen shows the refusal and asks again rather than stopping.

## Answers

A result. `ok` holds a record with one field, `who`, the name that
signed in. It comes when the session is over.

`err denied` when the name or the passphrase is wrong. The answer
does not say which, and it comes after a pause of two seconds.
`err refused` when the session could not be opened: no session slot
is free, the user's home is already open, or the session failed to
start. Both are strings.

The line fails when the session manager does not answer: that is a
fault, not a refusal, and a login screen run by init ends on it and is
started again, wired to the session manager that came back.

## Examples

```msh
login alice "alice-pass"
match (login $creds.user $creds.pass) { ok $s => (log ("session ended who=" + $s.who)); err $e => (log ("sign-in refused: " + $e)) }
while true { match (login $user $pass) { ok _ => nothing; err $e => (note $e) } }
```

## Needs

The session manager's own channel, given by a unit file as
`{ tag: sess, unit: ... }`. The command exists only in a script whose
unit has that, which is what makes a script a login screen. The copy
of the channel a user's session holds cannot open sessions, and a
shell does not have this command.

## See also

- [`enrolled`](enrolled.md), [`enroll`](enroll.md) for a machine with no user yet.
- [`passwd`](passwd.md) changes a passphrase from inside a session.
- [`login-start`](login-start.md) and [`login-wait`](login-wait.md), the two halves.
- [`gui`](gui.md) for the form that collects the name and passphrase.
- [Users and sessions](../users.md).
