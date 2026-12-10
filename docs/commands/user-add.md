# user-add

Make another user of this machine.

```sig
user-add [name: string, pass: string, options?: record]
    -> ok nothing | err (denied | not_found | exists | bad_name | signed_in | last_admin | yourself | home_elsewhere | no_session | refused)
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

`ok` with nothing, or `err` with a word, the same in a shell and in
a window's script.

`err` holds one word:

| Word | |
|---|---|
| `denied` | You are not an administrator. |
| `not_found` | There is no such user. |
| `exists` | There is a user of that name already. |
| `bad_name` | A name is 1 to 16 lowercase letters, digits, `-` and `_`. |
| `signed_in` | They are signed in; a user is removed when they are not. |
| `last_admin` | They are the only administrator, and a machine keeps one. |
| `yourself` | A user does not remove themselves. |
| `home_elsewhere` | Their home is on another machine, and is managed there. |
| `no_session` | This program has no session to ask from (the serial console's system shell has none). |
| `refused` | The record could not be written. |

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
