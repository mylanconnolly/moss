# notice-send

Show the user a notice: a title, a body, and what else it carries.

```sig
notice-send [title: string, body: string, options?: record]
    -> ok int | err string
```

`notice-send` posts a notice to the session's notice service and answers
its id. The service stamps who posted it: the name of the unit this
program runs as (`terminal` for a script at the Terminal's prompt). A
script cannot say otherwise, and an option this command does not know,
`origin` among them, is refused.

A notice with a `key` this program already used on a notice still in
the list updates that notice in place, with the same id: a progress
notice, say, that moves from 25% to 50%.

Nothing is cut to fit. A notice over a limit is refused with the limit
in words: a title is at most 80 bytes, a body 400, a button's label and
id 24, with at most three buttons; text is UTF-8 with no control
characters (no line breaks). One program may have 20 notices in the list
at a time, and post 10 at once, then 2 a second. `critical` is the
system's alone.

## Arguments

| Argument | |
|---|---|
| `title` | One line saying what it is about. |
| `body` | What the user is to know. May be empty. |
| `options` | A record: `icon`, an icon's name; `urgency`, `low` (in the list only), `normal` (the default) or `critical`; `progress`, a number from 0 to 1; `key`, a name this program gives the notice, to update it later; `buttons`, a list of labels, or of `{ id, label }`; `expires`, how many seconds it stays in the list. |

## Answers

`ok` with the notice's id. `err` with a sentence saying why it was not
posted.

## Examples

```msh
notice-send "Backup done" "412 files copied to the archive"
notice-send "Copying" "photos" { key: "copy", progress: 0.25 }
notice-send "Copying" "photos" { key: "copy", progress: 0.5 }
notice-send "Meeting" "In five minutes" { icon: "calendar-blank", expires: 300 }
```

## Needs

The session's notice service, given by the program's unit file as `{
tag: notices, unit: noticesvc }`. Without it the command stops with a
message saying the program holds no `notices` capability.

## See also

- [`notice-ask`](notice-ask.md) to post a question and wait for the answer.
- [`notice-list`](notice-list.md) and [`notice-clear`](notice-clear.md).
- [Notices](../notices.md), the guide.
