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

**Do not disturb** keeps banners away (all but a critical one) while
notices still collect under the bell, which is drawn struck through.
You can also **mute** one application: its notices are kept, but never
shown as a banner and never counted as new. Both are in Settings, under
Notifications, and do not disturb is also a switch at the top of the
list. And the Terminal tells you when a command you typed takes a
while and ends while you are in another window, as the Web app does
when a download finishes or fails out of sight (a press on its notice
brings the window back).

The machine tells you things too: that it joined a network or lost
it, that one of its services stopped unexpectedly (if you are an
administrator), that it is running hot, and that your home is nearly
full. These come in your list like any notice, named by what they are
about ("Network", "System", "Temperature", "Storage"), and obey do not
disturb and muting the same way, except that a critical one still
shows.

A notice can also be set for later: "Tea is ready" in ten minutes, "Wake
up" at 07:00 every weekday. The program that sets it may close; the
notice comes when it is due, as that program's, and waits in your home
across sign-out. The **Clock** sets its timers and alarms this way, and
an alarm of the Clock's comes even with do not disturb on. If an
administrator turns automatic update checks on, a notice says when
there is a newer system.

Other machines can tell you things too, if this machine's administrator
chose to follow them: the machine notices of another node (its network,
its failures, a battery running low there, a job that finished) come
into your list named by the node ("Network on node 2"). Nothing is
followed until someone asks, and each machine decides what it shares.

## How it works

```
  Terminal ──┐  notices (an end minted for "terminal")
  Calendar ──┼──────────────►  noticesvc  ◄──────── the top bar
  Software   │                 (one per      noticectl: every notice,
  Update   ──┘                  session)      read, dismissed, answered
                                 │    ▲
                                 │    └─────────── Settings
                                 │          noticeprefs: do not disturb,
                                 ▼          muting, sources, clear all
            your home: state/notices/history.msh, prefs.msh,
                       scheduled.msh (what is set for later)
```

**Who may post.** A program's unit file lists what it is handed. A
program whose file says `{ tag: notices, unit: noticesvc }` can post;
any other cannot. Today that is the Terminal (and so any script you
run at its prompt), Calendar, the Clock, Software Update, the Web app
(its pages cannot: they hold nothing but their way to the window) and
the session's update checker. Software Update posts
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

## Do not disturb and muting

The notice service decides what is shown, so these are its settings,
kept in its own folder of your home (`state/notices/prefs.msh`) and
changed only by asking it: from Settings, from the switch in the
list's header, or with the commands below.

| | Kept in the list | Counted by the bell | Shown as a banner |
|---|---|---|---|
| A notice, normally | yes | yes | if `normal` or `critical` |
| While do not disturb is on | yes | yes | only if `critical` |
| From a muted application | yes | not as new | only if `critical` |

- The service marks each notice with whether it may show as a banner,
  and the bar does as it is told. Turning do not disturb on, or muting
  an application, takes down any of its banners that are up; turning it
  off again does not bring back what came while it was on: that is in
  the list.
- A muted application is not told. A question it asks still waits for
  your answer, and is there in the list.
- At most 64 applications can be muted. An application you muted stays
  muted after it is removed, until you unmute it.
- **The bell** is drawn struck through while do not disturb is on.

**Settings → Notifications** has the do-not-disturb switch; every
application that has posted or may post (by its name and icon, or the
name of its unit if it has no application record) with its count and a
"Muted" switch; the Terminal's setting below; and "Clear all notices".
Settings is given a narrower end of the service than the top bar: it
can do exactly this, and cannot read what a notice says, press one of
its buttons, or dismiss one alone.

## The machine's notices

```
  network service ─┐ hubpost (an end minted for "net")
  init (failures) ─┼──────────────►  noticehub  ◄─────── the session manager
  thermal service ─┘                 (one per         hubwatch, control: the
                                      machine)        issuer of subscriptions
                                         ▲
                       a subscription    │  asked for on the session's
                       for the user's    │  `hubfeed` end, and read every
                       audience          │  quarter second (changes, rows)
                                         │
                                    noticesvc (each session)
```

**Who posts.** A system unit whose file gives `{ tag: hubpost, unit:
noticehub }`, introduced by its name like a program in a session, so a
machine notice always says which unit posted it. Today: the network
service ("Connected to the network", which goes by itself after two
minutes, and "The network is lost", which stays until it is back; one
replaces the other), init (a unit that stopped unexpectedly, for
administrators: one notice per unit, its count of failures updated in
place, critical once it is left stopped) and the thermal service on the
Raspberry Pi (warm at 75 C; critical at 85 C, where it slows the
processor; taken back once cool). A connected notice names the
interface and its address, and for a wireless network its name (as in
"Joined the wireless network ExampleNet"); never a passphrase.

**Who sees.** A machine notice is for `everyone` or for `admins`. The
session manager hands each graphical session a way to ask for a
subscription, and decides its audience from the user's record when it
is asked: an administrator's session sees both, anyone else's only the
notices for everyone. The hub sends a session nothing outside its
audience; nothing the session says changes that.

**Subscribe, not push.** The hub holds nothing of any session. Your
session's notice service asks the hub what changed, four times a
second, and reads what is new. A notice the poster withdraws (the
network came back) leaves your list. One you dismiss stays dismissed in
your sessions, and only yours; the next time you sign in, your list
goes on from where it was. If the hub is started again, the session
asks for a new subscription, sees that it is a new start, drops the
machine notices it had and reads afresh.

**Your home filling up.** Your home's own figures are your session's,
so this one is your notice service's, not the hub's: at 90% "Your home
is nearly full", at 97% "Your home is full" (critical), and gone once
it is under 88% again.

## Other machines' notices

```
  node 2                                 node 1, which follows node 2
  net, a job ─► noticehub                 noticehub ─► every session here
                 │    ▲                     ▲          (reads this hub,
   export:       │    │ its door,           │           as before)
   everyone      │    │ in the pool         │ a relay for node 2: the hub
                 │    └── open ──────┐      │ stamps "node 2" on each row
                 └── changes, rows ──┴─► hublink (a cursor per node)
```

**Subscribe, not push.** A machine never receives a notice it did not
ask for. This machine's administrator chooses which nodes to follow
([`hub-follow`](commands/hub-follow.md)); nothing is followed by
default. The hub's link service (`hublink`, one per machine) then asks
each followed node's hub what changed, twice a second, and puts what is
new into this machine's hub. Your session needs nothing new: it reads
this machine's hub as it always has, and a notice from node 2 is in
your list like any machine notice, named "Network on node 2" or
"backupjob on node 2".

**Which node.** The node a notice names is the one this machine looked
up through the fabric, whose certificate the fabric checked when the
two machines met. The other machine cannot name another: this
machine's hub stamps the node from the end the notice came on, minted
for that one node.

**What crosses.** A notice's title, body, icon, urgency and key. A
machine notice has no buttons or progress, so none are lost. A notice
the other machine calls critical is normal here, unless this machine's
administrator said that node may be critical (`critical: true` when
following it). The other machine's clock is not this one's: a notice
that goes by itself there leaves here when that machine says it went.

**What is shared.** Each machine decides with
[`hub-export`](commands/hub-export.md): its notices for everyone (the
default), for administrators too, or nothing. A notice a machine took
from a third node is never passed on. Whose sessions here see a
followed node's notices is this machine's choice: administrators only
by default, everyone if `audience: "everyone"`.

**Muting.** A notice from another node is a source of its own: muting
node 2's network (`notice-mute "net@node2"`) leaves this machine's
network notices as they are, and the other way round.

**When something goes wrong.** If the link to a node drops, or either
machine's link service is started again, it goes on from where it was:
this machine's hub keeps, beside that node's notices, how far it has
read. Nothing comes twice and nothing withdrawn there stays here. If
that node's hub is started again, its notices here go and are read
afresh. If it stops sharing, its notices here go, and
[`hub-follows`](commands/hub-follows.md) says "refused" and why; when
it shares again they come back. Unfollowing a node takes its notices
away at once.

**Your own sessions on other machines** are not followed. A user has
one session at a time in the whole fabric today (one home, served by
one session: see [Users](users.md)), so there is no second session of
yours to hear from. When there can be, the design is ready (ROADMAP,
"Notices, round 5").

## When a Terminal command finishes

A command you type at the Terminal's prompt that takes 10 seconds or
longer posts a notice when it ends, if the Terminal is not the window
you are in at that moment: "Finished: " and the command (cut short with
"…" if long), and how long it took, and the error if it failed. Clicking
it brings the Terminal back. If you are looking at the Terminal,
nothing is posted.

- Only what you type at the prompt: not the commands inside a script
  you `source`, and not scripts run by the system. A command that is
  itself waiting for you (another shell, an editor) counts like any
  other.
- The time is set in Settings → Notifications ("When a Terminal command
  finishes": off, 5 s, 10 s, 30 s, 1 min), or by hand as `notify_after`
  (seconds; 0 is off) in `conf/terminal.msh` in your home. A change
  holds from the next command.
- The notice is the Terminal's, like any a script posts there. A
  program you run in the Terminal can already post as `terminal`, and
  could post one that looks like this; it cannot do more than that.
- A shell on the serial console has no notice service and no window:
  it posts nothing and says nothing about it.

## Notices set for later

```
  a script ── notice-in 10m "Tea is ready" ──►  noticesvc  ──(10 min on)──► the list,
  (may end at once)                             keeps it in                  as the
  Clock ───── notice-at 07:00 "Alarm" ────────► scheduled.msh                script's
              { repeat: weekdays, alarm: true }      ▲
                                                     │ the zone, from the
                                                     │ locale service
```

**Two kinds of time.** `notice-in` is a wait ("10m", "1h30m"), on the
machine's steady clock: setting the wall clock does not move it.
`notice-at` is a time of day where you are ("07:00", or a date and a
time), and follows the clock: set the clock forward past it and it
comes, set it back and it waits, change your time zone and 07:00 is
still 07:00 where you are. A time of day may repeat: every day, every
weekday (Monday to Friday) or every week.

**Who sets it.** Any program that may post may set one, and it comes
as that program's, whether the program is still running or not. Each
program may have 50 waiting at once; one more is refused with the
reason. A program lists, cancels and switches off only its own; the top
bar's control end sees and cancels every one.

**When the session is down.** What is waiting is kept in your home
(`state/notices/scheduled.msh`, beside the history, written the same
way). One whose time came while you were signed out comes at your next
sign-in, once (a daily alarm missed three times comes once, and goes on
from its next time), and where the notice says how long ago it came,
it says when it was due instead: "was due 7:00 AM". The same is said of
one that came because the clock was set past it.

**Its buttons.** A notice set for later has no buttons of its
program's, since the program may not be there to hear them. It may
have the service's own instead, which the service carries out itself:
**Snooze 10 min** (it comes again ten minutes on; the minutes are the
program's choice, 1 to 60) and **Dismiss**, or Dismiss alone.

**Alarms and do not disturb.** A notice marked `alarm` breaks through
do not disturb, as an alarm clock does, and shows as a banner. Only a
program whose unit file says so may mark one (`alarms: true` beside its
notice service: today the Clock's); any other is refused, with the
reason. Muting the Clock still keeps its alarms quiet: you named it.

**The Clock.** Its timer and its alarms are notices set for later, so
they come with the Clock closed, and the Clock keeps no list of its
own: it shows what the service holds. See [The desktop](desktop.md).

**Update available.** When an administrator turns on "Check
automatically once a day" in Software Update (off unless they do), the
session's update checker asks the update server once a day and, when
there is something newer, posts "Update available: VERSION" with a
button that opens Software Update. It is a notice like any other (from
`updcheck`), and it installs nothing. See [Updating](updating.md).

```msh
notice-in 10m "Tea is ready"
notice-at 07:00 "Wake up" { repeat: daily }
notice-in 25m "Break" { key: "pomodoro", dismiss: true }
notice-scheduled | map { $it.time + " " + $it.title + " in " + (str $it.left) + " s" }
notice-cancel "pomodoro"
```

## The commands

For a program that posts:

| Command | |
|---|---|
| [`notice-send TITLE BODY [OPTIONS]`](commands/notice-send.md) | Post one; answers `ok ID`. |
| [`notice-ask TITLE BODY BUTTONS [OPTIONS]`](commands/notice-ask.md) | Post one and wait: `ok BUTTON-ID`, or `err` with `dismissed`, `expired`, `timed-out`, `cleared` or `gone`. |
| [`notice-list`](commands/notice-list.md) | This program's own, still in the list. |
| [`notice-clear [ID or KEY]`](commands/notice-clear.md) | Clear one, or all of this program's. |
| [`notice-in WAIT TITLE [BODY] [OPTIONS]`](commands/notice-in.md) | Set one for after a wait; answers `ok ID`. |
| [`notice-at TIME TITLE [BODY] [OPTIONS]`](commands/notice-at.md) | Set one for a time of day (options: `repeat`, and as `notice-in`). |
| [`notice-scheduled`](commands/notice-scheduled.md) | What is waiting: this program's own (every one, on the control end). |
| [`notice-cancel ID or KEY`](commands/notice-cancel.md) | Take one back before it comes. |
| [`notice-enable ID [on or off]`](commands/notice-enable.md) | Switch one off, keeping it, or on again. |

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

For Settings (the preferences end, `noticeprefs`; the control end may
ask them too):
[`notice-prefs`](commands/notice-prefs.md),
[`notice-quiet on|off`](commands/notice-quiet.md),
[`notice-mute NAME`](commands/notice-mute.md),
[`notice-unmute NAME`](commands/notice-unmute.md),
[`notice-sources`](commands/notice-sources.md) and
[`notice-dismiss-all`](commands/notice-dismiss-all.md). On the
preferences end the control end's commands are refused by the service:
"that is not this end's to ask".

For whoever holds the machine's init (an administrator's session, the
serial console, a system unit given its init), the hub's link to other
nodes:
[`hub-follow NODE [OPTIONS]`](commands/hub-follow.md) (options:
`audience`, `critical`),
[`hub-unfollow NODE`](commands/hub-unfollow.md),
[`hub-follows`](commands/hub-follows.md) and
[`hub-export [MODE]`](commands/hub-export.md) (`off`, `everyone`,
`admins`).

```msh
hub-follow 2
hub-follow 3 { audience: "everyone", critical: true }
(hub-follows).follows | map { $it.node + ": " + $it.state }
hub-export admins
```

For a system unit given the machine's hub (no application of a
session is):
[`hub-send TITLE BODY [OPTIONS]`](commands/hub-send.md) (options:
`audience`, `urgency`, `icon`, `key`, `expires`),
[`hub-withdraw KEY`](commands/hub-withdraw.md) and
[`hub-rows [SINCE]`](commands/hub-rows.md).

```msh
hub-send "Backup finished" "The nightly copy is done" { key: "backup", expires: 600 }
hub-send "Disk failing" "The second disk reports errors" { audience: "admins", urgency: "critical", key: "disk2" }
hub-withdraw "disk2"
```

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
| Set for later | 50 waiting a program, 200 in all; a wait from 1 second to a week; a snooze 1 to 60 minutes; no buttons or progress of the program's |

**The control end.** `notice-changes` answers `{ serial, unread, live, quiet }`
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

**Preferences.** `state/notices/prefs.msh` beside the history, written
the same way (beside the old one, then in its place) a quarter of a
second after a change. A file the service cannot read means do not
disturb off and nothing muted, one line in the log, and the file kept
as `prefs.bad`.

**Set for later.** `state/notices/scheduled.msh` beside the history,
written the same way when what is waiting changes, and at sign-out
(each wait by the wall time it is then due). A file the service cannot
read means nothing waiting, one line in the log, and the file kept as
`scheduled.bad`.

**What is logged.** A notice's id, who posted it and its sizes. Never a
title or a body. Do not disturb going on or off, and a source muted or
unmuted, with who asked.

## Known limits and bugs

- The list is moved through with the wheel; there is no scroll bar to
  drag and no keyboard movement inside it yet.
- If the notice service stops, the bell stays without a number until
  the session is started again: the bar cannot get a new end to it
  (the top bar's line in the log says so).
- Notices from your sessions on other machines are not followed: a
  user has one session in the whole fabric at a time.
- A notice set for later comes within a quarter of a second of its
  time while the session is up. A wait whose session ended comes by the
  wall time it was due then: a clock set while you were signed out
  moves it.
- A time zone change makes a time of day that is then past come at
  once, late, rather than skip to its next day.
- The Clock's paused timer lives in the Clock's window only: closing
  the window forgets it. A running timer's notice has no progress.
- Calendar has no events yet, so it has no reminders.
- There are no quiet hours, and no repeat finer than weekly (no
  "every second Tuesday").
- A machine follows at most 8 nodes and keeps at most 16 notices of
  each; one past that is refused here (the link service's log says
  so) until one goes there.
- What a machine exports is for every node that follows it alike:
  there is no list of which nodes may.
- What one look at a followed node reads crosses in one buffer of the
  fabric's (32 KB): a node exporting more than about fifty long notices
  at once cannot be read until some go (`hub-follows` says so).
- The link service starts at boot only on a machine whose profile
  lists it (the drills'); elsewhere it starts on the first
  `hub-follow`, `hub-follows` or `hub-export` after each start.
- A followed node's notice arrives within half a second of the look
  that finds it; a node that is unreachable is looked for again every
  two seconds.
- If the machine's hub is started again, what was in it is gone: the
  network service and the thermal service do not post again until they
  are themselves started again (a script given the hub, and init, ask
  for their end again and go on).
- A failure is told only for the machine's own units: a program of
  your session that fails is not.
- A machine notice that was already there when you signed in shows in
  the list, but as a banner only if it came after the top bar was up.
- Do not disturb is on or off: there are no quiet hours yet.
- A program with your whole home can also edit `prefs.msh` (as it can
  the history); the service reads it only when the session starts.
- A program with your whole home, read and write (the Terminal, Files),
  can edit the history file. Your own programs could always change your
  files; this is accepted for now.
- When the service stops (it is not restarted for a client that already
  had it), a program's commands answer that it has gone until the
  program is started again.
- A home with its own `conf/units/` does not use the session template,
  so it gets no notice service unless it lists one.

## Dig deeper

- DESIGN.md, "Notices: the service, and how it knows who is posting",
  "Notices: the machine's hub, and its sources", "Notices across the
  fabric" and "Notices set for later, the Clock, and update checks".
- `lib/notice.zig`: the list, its limits and its history, host-tested.
- `lib/hub.zig`, the machine's hub: its set, audiences, the cursor, and
  the sources' rules (`Presence`, `homeGauge`, `heatGauge`), and across
  the fabric the export, the relay's rows and cursor (`relayPost`,
  `relaySync`), the follower's steps (`relayBegin`, `relayRows`,
  `relayUrgency`) and the link's settings (`LinkConf`);
  `user/noticehub.zig`, the hub; `user/hubclient.zig`, a source's end;
  `user/hublink.zig`, the link to other nodes.
- `lib/noticetime.zig`, what is set for later: the times (`localToUnix`
  for a zone's skipped and repeated hours, `nextLocal`), the plan's
  limits, `takeDue` (late marking, repeats), `rezone`, `snooze` and the
  file, host-tested.
- `user/noticesvc.zig`, the service; `user/noticecmds.zig`, the commands;
  `user/init.zig`'s `giveIntroduced`, the introduction.
- `lib/notice.zig`'s `mayBanner` (the banner stamp), `endMay` (which end
  may ask what), `Prefs`, and the long command's `longCommandPosts` and
  `fitText`; `user/shell.zig`'s `longCommandDone`.
