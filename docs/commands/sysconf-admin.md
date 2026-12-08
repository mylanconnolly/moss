# sysconf-admin

Say whether this program may change the system's settings.

```sig
sysconf-admin
    -> bool
```

`sysconf-admin` reports whether the view of the system's settings
this program holds is writable. That view is the permission itself:
there is no separate flag to ask, and nothing a script can set to
change the answer.

A settings screen uses it to decide whether to show the system's
settings as editable.

## Arguments

None.

## Answers

`true` when `sysconf-write` would be allowed to write, `false` when
the view is read-only or cannot be asked.

## Examples

```msh
let admin = (sysconf-admin)
if (sysconf-admin) { sysconf-write locale (to-data { default: "en-GB" }) }
if (not (sysconf-admin)) { note "Only an administrator can change this." }
```

## Needs

A view of the system's settings, given by a unit file under the tag
`conf`. Without it the command does not exist. The session manager
hands a graphical session of an administrator a writable view and
everyone else a read-only one. A shell does not have this command.

## See also

- [`sysconf-read`](sysconf-read.md), [`sysconf-write`](sysconf-write.md).
- [Users and sessions](../users.md).
