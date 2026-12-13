# login-start

Sign a user in and answer as soon as their session is open.

```sig
login-start [name: string, pass: string]
    -> any
```

`login-start` is the first half of [`login`](login.md). It hands a
name and a passphrase to the session manager, which checks them and,
if they are right, opens a session for that user. It answers then,
while the session runs. [`login-wait`](login-wait.md) is the other
half: it waits for that session to end.

A sign-in form uses the two halves to stay up while the passphrase is
checked, which takes about two seconds. The form says "Checking…",
calls `login-start`, and either says the refusal or closes as the
session's desktop comes up. Then the script calls `login-wait`.

Only the name and the passphrase cross to the manager, as with
`login`, and the buffer they cross in is wiped afterwards. The script
never sees a key. If the script holds a console, the first
`login-start` hands it to the session.

## Arguments

| Argument | |
|---|---|
| `name` | The user's name. 1 to 16 bytes. |
| `pass` | The passphrase. 1 to 256 bytes. |

Both must be strings. A name or a passphrase of another length is
answered `err denied`, as a wrong one is.

## Answers

A result. `ok` holds a record `{ who, session }`: the name that signed
in and the session's number. Hand the whole record to `login-wait`.

`err denied` when the name or the passphrase is wrong, after a pause
of two seconds. `err refused` when the session could not be opened.
They are the same answers as `login`'s.

The line fails when the session manager does not answer.

## Examples

```msh
login-start alice "alice-pass"
match (login-start $user $pass) { ok $s => (login-wait $s); err $e => (log ("sign-in refused: " + $e)) }
let s = (login-start "alice" "alice-pass")?
```

## Needs

The session manager's own channel, given by a unit file as
`{ tag: sess, unit: ... }`, as for `login`. A shell does not have this
command.

## See also

- [`login-wait`](login-wait.md) waits for the session to end.
- [`login`](login.md) is both halves in one.
- [`gui`](gui.md): a state with `again: true` draws "Checking…" before
  the check begins.
