# notice-ask

Show the user a notice with buttons, and wait for one to be pressed.

```sig
notice-ask [title: string, body: string, buttons: list, options?: record]
    -> ok string | err string
```

`notice-ask` posts a notice as [`notice-send`](notice-send.md) does and
then waits until it is answered. It answers `ok` with the id of the
button the user pressed. Otherwise it answers `err` with one word:

| Word | |
|---|---|
| `dismissed` | The user closed the notice without pressing a button. |
| `expired` | Its `expires` time ran out first. |
| `timed-out` | Its `timeout` ran out first. The notice stays in the list. |
| `cleared` | This program cleared it (another of its own lines did). |
| `gone` | The notice service ended (the session is ending), or the notice was dropped. |

Any other `err` is a sentence saying why the notice was not posted.

The program waits in this command: a window's script that asks stops
drawing until the answer comes, so give it a `timeout`. When the
service ends, the wait ends with it.

## Arguments

| Argument | |
|---|---|
| `title` | One line saying what is asked. |
| `body` | The question. |
| `buttons` | One to three: labels (the label is the id), or `{ id, label }` records. |
| `options` | As for `notice-send`, without `buttons`, and with `timeout`: how many seconds to wait, from 1 to a day. Without it the wait has no end of its own. |

## Answers

`ok` with the pressed button's id, or `err` with one of the words above
or a sentence.

## Examples

```msh
let answer = (notice-ask "Restart now?" "The update is installed" [{ id: "now", label: "Restart" }, { id: "later", label: "Later" }] { timeout: 600 })
match $answer {
  ok $b => ("pressed " + $b)
  err $why => ("no answer: " + $why)
}
notice-ask "Keep the download?" "It is 2 GB" [keep, delete]
```

## Needs

The session's notice service: `{ tag: notices, unit: noticesvc }` in the
unit file.

## See also

- [`notice-press`](notice-press.md), how the answer is given.
- [Notices](../notices.md), the guide.
