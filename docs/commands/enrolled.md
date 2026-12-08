# enrolled

Say whether this machine has any user yet.

```sig
enrolled
    -> bool
```

`enrolled` asks the session manager whether any user's record is on
the volume. It is the question a first boot asks to decide between
making the first account and showing the login.

## Arguments

None.

## Answers

`true` when at least one user exists, `false` when none does.

It is a plain `bool`, not a result. When the manager refuses to say,
or does not answer, the line fails: a refusal is never read as
"nobody".

## Examples

```msh
enrolled
if (not (enrolled)) { enroll admin "a long passphrase" }
while (not (enrolled)) { sleep 1000 }
```

## Needs

The session manager's own channel, given by a unit file as
`{ tag: sess, unit: ... }`. The command exists only in a script whose
unit has that: the first-boot setup and the login screens. Asked over
the copy of the channel a user's session holds, the manager refuses
and the line fails. A shell does not have this command.

## See also

- [`enroll`](enroll.md) makes the first user.
- [`login`](login.md) opens a session.
- [Users and sessions](../users.md).
