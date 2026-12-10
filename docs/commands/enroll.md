# enroll

Make the machine's first user, an administrator.

```sig
enroll [name: string, pass: string, options?: record]
    -> any
```

`enroll` asks the session manager to make an account on a machine
that has none. The account is an administrator's. The passphrase
seals a new identity for the user and is not written anywhere.

It works once. As soon as any user exists the manager refuses, after
a pause of two seconds. Later accounts are made by an administrator
with [`user-add`](user-add.md), which is the same request asked from
a session.

## Arguments

| Argument | |
|---|---|
| `name` | The user's name. 1 to 16 characters: lowercase letters, digits, `-` and `_`. |
| `pass` | The passphrase. 1 to 256 bytes. |
| `options` | Optional. A record. `disk`: the largest the user's files may grow to, as a number of bytes (`20gb`) or as text a person typed (`"20gb"`, `"500 mb"`; `""` and `"none"` for no limit). At least 16 MB. Left out, the home has whatever room the disk has. |

The name and the passphrase must be strings, or the line stops.

## Answers

A result. `ok` holds the name, as a string.

`err` holds a sentence, not a word, meant to be shown to the person:

- "a name is 1 to 16 letters and a passphrase 1 to 256" when either
  is empty or too long.
- "that name cannot be used (lowercase letters, digits, - and _)".
- "a size is written like 20gb or 500mb", and "a home is at least
  16mb".
- "this machine already has users".
- "the account could not be written".
- "refused" for anything else the manager would not do.

The line fails when the session manager does not answer.

## Examples

```msh
if (not (enrolled)) { enroll admin "a long passphrase" }
enroll admin "a long passphrase" { disk: 200gb }
match (enroll $name $pass) { ok $who => ("welcome, " + $who); err $e => ("That did not work: " + $e) }
```

## Needs

The session manager's own channel, given by a unit file as
`{ tag: sess, unit: ... }`. The command exists only in a script whose
unit has that: the first-boot setup and the login screens. The copy
of the channel a user's session holds is not enough, and a shell does
not have this command. On the serial console the shell asks for the
first account itself, before its prompt.

## See also

- [`enrolled`](enrolled.md) says whether there is a user yet.
- [`login`](login.md) opens a session for one.
- [`passwd`](passwd.md) changes a passphrase afterwards.
- [Users and sessions](../users.md).
