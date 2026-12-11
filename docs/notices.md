# Notices

## In one breath

A notice is a short message a program leaves for you: an update is
ready, a copy has finished, a question with two buttons. Each graphical
session has one notice service that keeps your list of them. A program
can post one only if its description says it may, and the notice always
says which program posted it, because the system says so, not the
program. Your list is kept in your home, so it is there the next time
you sign in.

A bell at the right of the top bar, by the clock, counts the notices in
your list: the number is in the accent colour while any are new to you,
and muted once you have seen them; there is no number when the list is
empty. A new notice also shows for a few seconds as a banner at the top
right of the screen, and stays in the list after its banner goes. Click
the bell to see the list.

## How it works

```
  Terminal ──┐  notices (an end minted for "terminal")
  Calendar ──┼──────────────►  noticesvc  ◄──────── the top bar (next)
  Software   │                 (one per      noticectl: every notice,
  Update   ──┘                  session)      read, dismissed, answered
                                   │
                                   ▼
                    your home: state/notices/history.msh
```

**Who may post.** A program's unit file lists what it is handed. A
program whose file says `{ tag: notices, unit: noticesvc }` can post;
any other cannot. Today that is the Terminal (and so any script you
run at its prompt), Calendar and Software Update. Software Update posts
when a check finds a newer system, and again (the same notice, updated)
when one is installed and needs a restart; the restart is the window's
own button.

**Who posted it.** The service never takes a program's word for its
name. When the session starts a program whose file gives it the notice
service, the session's init introduces that program to the service by
the name of its unit file, and the service makes an end of its channel
for that name alone. Every notice that arrives on that end is stamped
with that name. A script at the Terminal's prompt posts as `terminal`.
Asking init for the service by name (`dial noticesvc`, `launch
noticesvc`) is refused: there is no way to reach it that is not an
introduction.

**What a notice is.** Data, never a program's own drawing: a title, a
body, an icon's name, an urgency, an optional progress from 0 to 1, up
to three buttons, an optional key and an optional expiry. `low` goes to
the list only, `normal` will also show as a banner, and `critical` (the
system's alone; a program's is refused) will stay up.

**How a notice ends.** It stays in the list until the program clears it,
you dismiss it, you press one of its buttons, or its expiry passes. A
program can wait for the answer: it gets the button's id, or the word
for what happened instead. When the program that posted a notice exits,
the notice stays in your list without its buttons, since nobody would
hear the answer.

## What you see

**The bell.** Click it to open the list; opening it marks every notice
as seen. Click it again, click anywhere else, or press Escape to close
it.

**Banners.** A notice of urgency `normal` shows as a banner under the
top bar at the right: which application it came from (its name and
icon from the application's description, never from the notice), how
long ago, the title, the first two lines of the body, a progress bar if
it has one, and its buttons.

- It hides after about five seconds, or fifteen when it asks a
  question (it has buttons). While the pointer is over it, it waits. A `critical` notice's banner stays until you close it.
- At most three show at once, the newest on top; more wait their turn.
- The cross hides the banner; the notice stays in the list, unread.
- A button answers the program that asked, and the banner goes.
- A click on the rest of the banner brings its application up (as the
  dock does), marks the notice read, and hides the banner.
- A `low` notice never has a banner: it is in the list only. Nor does a
  notice that arrives while the list is open: you see it there.
- A notice updated in place by its key (a progress moving) changes its
  banner where it is, without starting its time again. One whose
  banner has gone does not show again, unless it became a question (it
  gained buttons) or more urgent.
- A notice that is answered, dismissed, cleared or expired loses its
  banner at once.

Banners float above every window, and never take the keyboard: typing
goes on in the window you were typing in, and a click beside a banner
reaches the window under it. While the sign-in form is on the screen
no banner is shown at all, so nothing can sit over it or look like part
of it.

**The list.** The newest first, each with the same parts as a banner
and a cross that clears it, and "Clear all" at the top. "No notices"
when there are none. Long lists scroll with the wheel. A click on an
entry brings its application up and closes the list. A notice's
buttons are there only while the program that posted it is running.

## The commands

For a program that posts:

| Command | |
|---|---|
| [`notice-send TITLE BODY [OPTIONS]`](commands/notice-send.md) | Post one; answers `ok ID`. |
| [`notice-ask TITLE BODY BUTTONS [OPTIONS]`](commands/notice-ask.md) | Post one and wait: `ok BUTTON-ID`, or `err` with `dismissed`, `expired`, `timed-out`, `cleared` or `gone`. |
| [`notice-list`](commands/notice-list.md) | This program's own, still in the list. |
| [`notice-clear [ID or KEY]`](commands/notice-clear.md) | Clear one, or all of this program's. |

At the Terminal's prompt:

```msh
notice-send "Backup done" "412 files copied"
notice-send "Copying" "photos" { key: "copy", progress: 0.25 }
notice-send "Copying" "photos" { key: "copy", progress: 0.75 }
notice-list | map { $it.title }
notice-clear "copy"
```

A question, with an answer to act on:

```msh
let a = (notice-ask "Keep the download?" "It is 2 GB" [keep, delete] { timeout: 300 })
match $a {
  ok $b => ("you chose " + $b)
  err $why => ("no answer: " + $why)
}
```

For the top bar (the control end, which no application holds):
[`notice-rows`](commands/notice-rows.md),
[`notice-press ID BUTTON`](commands/notice-press.md),
[`notice-dismiss ID`](commands/notice-dismiss.md),
[`notice-seen [ID]`](commands/notice-seen.md) and
[`notice-changes [SINCE] [TIMEOUT]`](commands/notice-changes.md).

A program not given the service, such as a session on the serial
console, gets a plain error from each: it holds no `notices`
capability. Nothing is printed or logged in the notice's place.

## In detail

**Limits.** Each is a refusal that says which, never a cut:

| | |
|---|---|
| Title | 1 to 80 bytes |
| Body | up to 400 bytes |
| Buttons | up to 3; a label and an id of 1 to 24 bytes each, ids different |
| Icon, key | up to 32 bytes |
| Text | valid UTF-8, no control characters (no line breaks, tabs or escapes) |
| Progress | 0 to 1 |
| Expires | 1 second to a week |
| Live notices | 20 a program (clear one, or update one by its key) |
| Rate | 10 at once, then 2 a second, a program; an update by key counts |
| Critical | the system's only |
| The list | 200 notices kept in all, live or not; the oldest no longer live goes first |

**The control end.** `notice-changes` answers `{ serial, unread, live }`
and can wait for the serial to move, so a reader learns of a new notice
the moment it is posted, or asks once per tick at no cost beyond the
question. The top bar asks on its tick, every tenth of a second, and
reads the list only when the serial moved: a banner is up within a
tick of the send.

**History.** The service writes the whole list to
`state/notices/history.msh` in your home a quarter of a second after a
change, beside the old one and then in its place, and your home commits
it within two seconds, and at sign-out. It is the one folder of your
home the service is given. It is the same notation as every settings
file. A file it cannot read (edited by hand, cut short) means an empty
list and one line in the log; the file is kept as `history.bad`.

**What is logged.** A notice's id, who posted it and its sizes. Never a
title or a body.

## Known limits and bugs

- The list is moved through with the wheel; there is no scroll bar to
  drag and no keyboard movement inside it yet.
- If the notice service stops, the bell stays without a number until
  the session is started again: the bar cannot get a new end to it
  (the top bar's line in the log says so).
- There is no machine-wide hub yet: the system's own notices (a network
  joined, a unit that failed, a full home) and notices from your
  sessions on other machines are later parts. So is a notice set for a
  later time.
- A program with your whole home, read and write (the Terminal, Files),
  can edit the history file. Your own programs could always change your
  files; this is accepted for now.
- When the service stops (it is not restarted for a client that already
  had it), a program's commands answer that it has gone until the
  program is started again.
- A home with its own `conf/units/` does not use the session template,
  so it gets no notice service unless it lists one.

## Dig deeper

- DESIGN.md, "Notices: the service, and how it knows who is posting".
- `lib/notice.zig`: the list, its limits and its history, host-tested.
- `user/noticesvc.zig`, the service; `user/noticecmds.zig`, the commands;
  `user/init.zig`'s `giveIntroduced`, the introduction.
