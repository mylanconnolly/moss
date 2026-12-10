# user-add

Make another user of this machine.

```sig
user-add [name: string, pass: string, options?: record]
    -> ok nothing | err (not_found | denied | no_such_user | exists | no_session | refused | no_room | home_elsewhere | bad_name)
```

`user-add` asks the session manager to make an account. Only an
administrator's session may: anyone else is told no. The passphrase
seals a new identity for the user and is not written anywhere; they
change it themselves with [`passwd`](passwd.md) once they are in.

The new user's home is made the first time they sign in, encrypted
under their identity. With no `disk` it has whatever room the disk
has, shared with every other home that has no limit; with one, the
home is that size and no larger.

This is the request the first-boot screen makes for the machine's
first user ([`enroll`](enroll.md)). There is one way a user is made.

## Arguments

| Argument | |
|---|---|
| `name` | The user's name. 1 to 16 characters: lowercase letters, digits, `-` and `_`. |
| `pass` | Their first passphrase. 1 to 256 bytes. |
| `options` | Optional. A record. `disk`: the largest their files may grow to, as bytes (`20gb`) or text (`"20gb"`); at least 16 MB; left out, no limit of their own. `admin: true`: the user is an administrator. |

## Answers

In a shell: `ok` with nothing, or `err` with a word. `denied`: you
are not an administrator. `exists`: there is a user of that name.
`bad_name`: the name cannot be used. `no_session`: this shell is not
a session's (the serial console's system shell is not).

In a window's script the `err` is a sentence to show the person, and
`ok` holds the name.

A size that is not one, or one under 16 MB, stops the line.

## Examples

```msh
user-add carol "a first passphrase"
user-add carol "a first passphrase" { disk: 20gb }
user-add dave "another one" { admin: true, disk: 100gb }
```

The line is not kept in the shell's history: it holds a passphrase.

## Needs

A session, and for it to be an administrator's.

## See also

- [`user-limit`](user-limit.md) changes the size later.
- [`passwd`](passwd.md) for the user to choose their own passphrase.
