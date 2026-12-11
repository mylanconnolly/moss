# hub-send

Post a machine notice: a fact a system unit owns, for the people
signed in.

```sig
hub-send [title: string, body: string, options?: record]
    -> ok int | err string
```

`hub-send` posts a notice to the machine's notice hub and answers its
sequence number. Every graphical session whose user is in the notice's
audience reads it from the hub and lists it as a notice from the
system, named by the unit that posted it: the hub stamps that name from
the end init introduced, never from anything the script says.

A notice with a `key` this unit already has a notice under replaces
that notice, with a new number: sessions read it again as a new fact.
[`hub-withdraw`](hub-withdraw.md) takes it away when the condition ends.

The limits are a session's (a title is at most 80 bytes, a body 400,
UTF-8 with no control characters; ten at once, then two a second, and
twenty live from one unit), and 64 machine notices in all. A machine
notice has no buttons: the hub holds no session, and nobody would hear
the answer. `critical` is allowed here, the system's own: it stays on
the screen and shows through do not disturb.

## Arguments

| Argument | |
|---|---|
| `title` | One line saying what happened. |
| `body` | What the user is to know. May be empty. |
| `options` | A record: `audience`, `everyone` (the default) or `admins` (administrators' sessions only); `urgency`, `low`, `normal` (the default) or `critical`; `icon`, an icon's name; `key`, to replace or withdraw it later; `expires`, how many seconds it stays. |

## Answers

`ok` with the notice's sequence number. `err` with a sentence saying why
it was not posted.

## Examples

```msh
hub-send "Backup finished" "The nightly copy is done" { key: "backup", expires: 600 }
hub-send "Disk failing" "The second disk reports errors" { audience: "admins", urgency: "critical", key: "disk2" }
```

## Needs

The machine's notice hub, given by a system unit's file as `{ tag:
hubpost, unit: noticehub }`. Without it the command stops with a
message saying the program holds no `hubpost` capability. A session's
programs are never given it.

## See also

- [`hub-withdraw`](hub-withdraw.md) and [`hub-rows`](hub-rows.md).
- [Notices](../notices.md), the guide.
