# The desktop

## In one breath

After you sign in, moss shows a desktop: a bar across the top with
menus and a clock, a dock at the bottom with the applications, and
windows you can move, resize, maximize and minimize. Every window is
its own sandboxed program, given only what it needs: the editor can
reach the files you open with it and nothing else, and a web page
cannot reach your files at all. Signing out ends everything you
started and returns to the login screen.

## Signing in and out

The login screen asks for a name and a passphrase. It is a *trusted*
window: its three dots are grey and do nothing, what you type into it
reaches no other program, and only the system can put one up, so a
program cannot imitate it to collect your passphrase.

Enter in the name field moves to the passphrase field. A field left
empty is pointed out on the form. While the passphrase is checked,
which takes a couple of seconds, the form stays up and says
"Checking…", its fields and button greyed; what you type meanwhile is
thrown away. A name and passphrase that do not work are refused with
one sentence, which never says which of the two was wrong, in the same
window: the name is still in it and the passphrase field is empty,
ready for the passphrase again. A right one closes the form as your
desktop comes up. If the screen
itself stops, the system starts it again. If it keeps stopping, a page
says that signing in is not available, and restarting the machine
tries again.

To leave, open the **Moss** menu at the left end of the top bar:

| Item | What it does |
|---|---|
| Applications… | Lists every application, including the ones not on the dock. |
| About This System | What this system is. |
| Settings… | Opens Settings. |
| Log Out | Ends your session; the login screen returns. |
| Restart, Shut Down | The whole machine. |

## The applications

On the dock:

| Application | What it is for |
|---|---|
| Settings | Appearance (text size, light or dark, contrast), language, display resolution, the network's interfaces, and the time zone. |
| Files | Browse your files, make folders, rename and delete; open a text document in Editor or a picture in Pictures. |
| Terminal | The `msh` shell in a window. |
| Editor | Text documents, in tabs. |
| Web | A browser whose pages are each a sandboxed program. |
| Demo | The controls the interface is built from, to look at. |

From **Applications…** only: **Activity** (what is running, what it
costs, and a way to stop an application), **Logs** (the machine's
log, this boot's and the ones before; an administrator's only), **Nodes** (other moss machines
pooled with this one), **Pictures**, **Help**, **Calendar**, **Clock**, **Calculator**,
**Users**, **Disks**, **Permissions** and **Software Update** (an administrator's; see [Updating](updating.md)).

### Help

These pages, in a window: the guides and every command's page in a
list on the left, the page on the right. Type a phrase in the field
and press Enter to see only the pages that say it; **Clear** brings
the lists back. A link from one page to another is followed in place
and the list follows it.

The pages are the ones `help` shows at a shell and the ones on the
site. They are drawn by the same engine as the browser's pages, in a
sandbox of their own, and Help has no network: a link that leaves
the documentation does not open, and the line under the page says
where it pointed.

Not there yet: no back and forward, no search inside a page, and a
link to somewhere else cannot be sent to the browser.

### Logs

**Logs** is the machine's log: every line the kernel and every
program wrote, with its time and its source. It is an administrator's:
the log is every program's, so anyone else's session is not handed
it and the window says so.

On the left, the boots and the sources. **This boot** is the log as
it is written, the newest line at the bottom; **Pause** holds it still
to read, **Resume** catches up. Below it are the boots before, kept on
the disk, newest first: after a crash, a hang or a restart, the boot
that went wrong is there to read. Pick a source to see only the lines
one program wrote, or type a phrase and press **Filter** for the lines
that say it. Select a line to read the whole of it under the table.

Times are shown in your time zone, which the column's title names.

**Copy line** puts the selected line on the clipboard, and **Copy
shown** the newest lines shown that fit on it (4 KB). **Save shown…**
asks where to save every line that passes the filters, and **Save
boot…** the whole boot (for this boot, everything kept of it so far),
as a text file of any size: that is how a boot's log is taken off the
machine, to send to someone. A saved file's times are UTC, and its
first line says so.

Under the boots, how much is kept: "1.2 MB of 16 MB, 3 of 8 boots, 30
days". **Forget…** deletes the boot you are looking at, or every
earlier one, after asking. **Limits…** sets how much is kept: how
many boots, for how many days, how much in all and for one boot. When
any is reached the oldest boot goes; this boot's never does.

What is kept: by default the last eight boots and thirty days, at most
2 MB a boot (its start and its newest lines) and 16 MB in all. The log
is written once a second, and a line that says something went wrong
(a program crashed, a service died) at once; everything is written
when the machine is restarted or shut down from the menu. A crash of
the whole machine stops the keeping with everything else, so the last
lines before one (a quarter of a second for one that says something
went wrong, up to three for any other), and a kernel panic's own
lines, are not on the disk when it stops. After a warm reset (a
restart, a panic, a hang someone reset) the next boot reads them back
from memory the reset left alone and adds them, and the boot is
listed as "ended by a panic" or "stopped unexpectedly", the recovered
lines set between two lines that say so. A boot that panicked before
the log keeper started is listed as a boot of its own. Only the power
going off loses them. See [Filesystems and
views](filesystem.md#the-kept-log) for where it is kept and the
format of a saved file.

### Disks

**Disks** shows how full the system volume is and whether it is
encrypted, and how much room each user may take. An administrator
also sees the machine's disks and their partitions: which is the
boot partition, which a moss volume, and how large each is.

It only shows. Unlocking a volume, formatting and partitioning are
not in it yet.

### Permissions

**Permissions** lists your session's applications. Select one and it
says, in words, everything that application can reach: your files or
only the one you open, the network, the clipboard, the screen. A
program in moss can reach what it was handed when it was started and
nothing else, so the list is complete: what is not on it, the
application cannot touch.

Where an application asked for something your session does not have
(a thing only an administrator's session is handed), that is listed
apart, as asked for and not given.

It shows and does not change: what an application is handed is set
by the system's description of it.

### Calculator

**Calculator** works sums out exactly. It keeps every number as a
fraction of whole numbers, so `0.1 + 0.2` is `0.3`, and a third
multiplied by three is `1`. [Exact arithmetic](arithmetic.md) says
how, and how to read its answers. Type the sum or press its keys, and
**=** or Enter; Escape clears it. Typing and keys mix: the field keeps
the keyboard whatever was clicked, and a key writes where the caret
is. Everything on the keys can be typed: `*` for `×`, `/` for `÷`,
`sqrt` for `√`, `pi` for `π`, `deg` for `°`.

At the top is the display: the last sum, the sum being written, the
answer in large figures, and under it how exact the answer is: the
fraction it is (`exactly 1/3`), its exact form (`exactly 2√2`), or that
it goes on. A long answer is drawn smaller rather than cut. Answers
are written as [Exact arithmetic](arithmetic.md#reading-an-answer)
describes: `0.(3)` repeats, `…` is cut and never rounded.

The last answer is `ans`. After **=**, an operator, pressed or typed,
carries on from it: the field becomes `ans×`, and `ans` is the answer
itself and not the digits that were shown, so `1/3` then `× 3` is `1`.
A digit or a function begins a new sum. `ans` can be written, or
pressed, anywhere in a sum. A sum that fails leaves `ans` as it was;
before the first answer there is none, and a sum that uses it says
so.

It adds, subtracts, multiplies, divides, takes powers (`^`, `x²`) and
percentages, and takes roots (`√`), `π` and `e`, `ln`, `log`, `sin`,
`cos` and `tan`, in radians or with `°` after a number. **inv** turns
the trigonometry keys into `asin`, `acos` and `atan`, and `ln` and
`log` into `exp` and `10^x`. A function key writes its name and a
bracket, `sin(`; close it with `)`. Pressed after a number, a
function or a constant is multiplied by it: `2` then `π` is `2×π`.
These are kept exactly where they can be: `√2 × √2` is `2`,
`sin(30°)` is `0.5`.

Beside the keys is the history: the last eight sums and what they
came to. Press one to bring its answer back as `ans`, shown as if it
had just been worked out, to carry on from. It is the window's own, and goes when the
window closes. Made larger, the window gives the keys and the history
the room.

One kind of answer is not certain, and is marked `≈`
(`sin(1)^2 + cos(1)^2` is `≈ 1`); a sum that divides by such a value is
refused. [Exact arithmetic](arithmetic.md#what-is-refused-and-why) says
why, and what else is refused.

### Files

**Files** shows your home: places on the left (your home, other moss
machines on the network), the folder you are in on the right, and
its path in the title bar, each part of it a way back. Open a folder with a
double-click or Enter; **Up**, Backspace or `Alt`+`Up` goes to the
folder above. Click a column's header to order by it (name, kind,
size, when it was changed); a second click turns the order round.
Folders always come first.

| Keys | What they do |
|---|---|
| `Shift`+`Cmd`+`N` | A new folder: name it and press Enter. |
| `F2` | Rename the selected file or folder. |
| `Delete` | Delete the selected file or folder, after asking. |
| `Enter`, `Cmd`+`O` | Open the selection. |
| `Backspace`, `Alt`+`Up` | The folder above. |
| `Up`, `Down` | Move the selection. |

**New Folder**, **Rename** and **Delete** are on the toolbar and in
the File menu too. Each asks first, on a sheet over the window. A
name that is already taken, empty, or one the disk will not have (a
`/`, or longer than 56 bytes) is refused there, saying why, and the
sheet stays for another. Deleting asks every time, and names what
goes: a folder's contents are counted at every depth (`It holds 3
folders and 12 files`), and go with it. There is no bin: a deleted
file is gone.

None of this reaches past the view Files was given: a read-only view,
or another machine's files, offer no New Folder, Rename or Delete.
Moving, copying, a bin, choosing several files at once, dragging and
searching are not there yet.

### Editor

**Editor** edits text documents, each in a tab. Open and Save go
through the dialog below; the Editor sees only the documents you
choose.

A document whose name ends in `.msh` (a script, a unit file, a
setting: everything the system itself is written in) is coloured as
msh: comments, strings and the `${name}` inside them, numbers,
keywords, `$variables`, operators and brackets, and the names of
commands, functions and record keys each in their own colour. The
colours follow the theme, light, dark and high contrast, and each
reads as body text on the page; a selection is the same over any of
them. A document named anything else, or not saved yet, is plain.
Saving an untitled document under a `.msh` name colours it from then
on. The colours are the interpreter's own reading of the text, so a
string left open colours what follows it as string, as `msh` would
read it, until its closing quote. Colouring is only on the screen:
what is saved or copied is the text.

An `.msh` document is also checked once you pause typing: a problem
is underlined (solid for an error, dashed for a warning), marked in
the margin (a dot for an error, a ring for a warning), and said at
the bottom when the caret is on its line; the bottom line also counts
the errors and warnings in the document. **F8** goes to the next
problem, error or warning, and **Shift F8** to the one before. Once
the text reads as msh, the checks are [the linter's](msh-tools.md#mshlint-the-linter):
an error is what would fail when the line runs (a `$name` nothing
binds, a function given the wrong number of arguments, a `match` arm
that can never be reached), a warning what runs but probably not as
meant (a `let` or a parameter nothing reads; a name that starts with
`_` is meant unused).

As you type a name, the Editor offers what could go there, in a list
under the caret: where a command starts, the language's own words
(`let`, `if`, `match` ...), every command with its family (Files, The
network ...), and the functions the document defines; after `$`, the
names in scope there (a `let` above, a function's parameters, `$it`
in a block); after `run` or `use`, the programs on your store and the
system's. The line under the list says what the selected one does, in
the words of its page in [the command reference](commands/README.md).
It comes by itself when you stop typing for a moment, and at once
with **Ctrl Space**. **Up** and **Down** choose, **Enter** or **Tab**
puts the choice in place of the word, **Esc** closes the list, and a
click on a line takes it. Anything else you type goes into the
document as ever and the list narrows to match; when what you have
typed is already the whole name, Enter and Tab are the document's.

A unit file (a `.msh` document in a `conf/units/`, `conf/session/` or
`conf/sessiongui/` folder) is checked and completed as what it is: a
key the system does not read is a problem that names the key you
probably meant (`esential` is `essential`), and so is a value of the
wrong kind (`essential: yes`) or one that is not among those a key
takes (an image the system does not have, a capability tag that does
not exist). An error is what makes the system refuse the unit file; a
warning is what it reads but leaves out. Completion offers the keys
of the record the caret is in (a give's keys inside a give), each with
a line saying what it does, and the words a key takes: capability
tags after `tag:`, images after `image:`, grants in `grant: [...]`,
`true` and `false`. Unit names (after `unit:` or `after:`) are not
offered.

Checking and completion are done by a program of their own (the msh
checker), which is lent a copy of the text. If it ever fails, your
typing and your unsaved changes are not touched: the Editor says that
checking stopped, and starts a fresh checker the next time it needs
one.

### How full your home is

The bottom of **Files** says how much your home holds and how much
room it has left, with a bar for the share used. With a limit on
your home the room is what is left of the limit; without one it is
what the disk has left, which everyone's files draw on.

### Users

**Users** shows the accounts on this machine. Anyone can change
their own passphrase there. An administrator also sees every user,
and can:

- **add a user**, with their first passphrase and, if wanted, the
  largest their files may grow to (`20gb`); left empty, they have
  whatever room the disk has;
- select a user to **change that limit**, make them an
  **administrator** or stop them being one;
- **remove a user**, which takes two presses and removes everything
  in their home for good.

A machine keeps at least one administrator, nobody removes
themselves, and a user who is signed in is not removed. A change to
someone's limit or role is in force the next time they sign in.

Adding a user and changing a passphrase take a few seconds, because
the passphrase is stretched into a key (and a wrong one is answered
after a pause). Meanwhile the window says "Creating the account…" or
"Changing the passphrase…", with the page's fields and button greyed,
and what you type is thrown away. The outcome is said in the same
place, and the passphrase fields are emptied whatever it is; a
refused new user keeps the name and the limit you typed.

### The bell: notices

At the right of the top bar, by the clock, a bell counts the notices
programs have left you. The number is in the accent colour while any
are new, muted once you have seen them, and absent when there are
none. A new notice also shows for a few seconds as a banner at the top
right; it stays in the list after the banner goes. Click the bell for
the list: each notice says which application it came from, and has a
cross to clear it; "Clear all" clears every one. A banner's buttons
answer the program that asked; a click on the rest of a banner or a
list entry brings that application up. See [Notices](notices.md).

**Do not disturb** is a switch at the top of the list (and in Settings):
while it is on the bell is drawn struck through, notices still collect
and are counted, and none shows as a banner unless it is critical.

### Notifications in Settings

**Settings → Notifications** has the do-not-disturb switch; every
application that has notices for you, or may post them, by its name
and icon, with how many it has and a **Muted** switch (a muted
application's notices stay in the list, but never banner and are not
counted as new); **When a Terminal command finishes**: off, 5 s, 10 s
(the default), 30 s or 1 min, how long a command typed in the Terminal
must take before its end is told with a notice when you are in another
window; and **Clear all notices**. The notice service keeps the first
two in your home and they hold at your next sign-in; the Terminal's
time is the Terminal's own setting, `conf/terminal.msh`.

### The clock and the calendar

Press the clock on the top bar and Calendar opens: the date and time
where your time zone is, and the month with today marked. The arrows
step a month back and forward, **This month** returns, and **Change
time zone…** opens Settings. The names of the months and days are
your language's, and the week begins on Sunday or Monday as it does
where your language's region is.

It shows the month and nothing more: there are no events or
reminders, and nothing to pick a date for.

### The Clock

**Clock**, under Applications, has three tabs.

- **Clock**: the time in large figures, the date, and your time zone,
  with **Change time zone…**, which opens Settings.
- **Timer**: type minutes and seconds and press **Start**, or press 1,
  5, 10 or 25 min to start at once. While it runs it shows the time
  left and when it will be up, with **Pause** and **Cancel**. When it is
  up a notice says so ("Timer: 5 min is up") with a **Dismiss** button.
- **Alarms**: each alarm's time, how often (**Once**, **Every day**,
  **Weekdays**), a switch to turn it off without deleting it, and a
  cross that deletes it. Type a time (`07:00`, 24 hours), choose how
  often, and press **Add alarm**. When an alarm comes its notice has
  **Snooze 10 min** and **Dismiss**.

A timer and an alarm are notices set for later in your session's
notice service (see [Notices](notices.md)), so they come with the
Clock closed, and after you sign out and in again; one that came while
you were signed out comes at your next sign-in, saying when it was
due. The Clock keeps no list of its own: it shows what the service
holds. Its timers and alarms come even with do not disturb on, as an
alarm clock does: its unit file lets it, and no other application's
does. Muting the Clock in Settings keeps them quiet.

A paused timer is kept only while the Clock's window is open. There is
no stopwatch.

### The time zone

**Settings → Date & Time** shows what your session's clocks say and
lists the world's time zones. Type part of a name (`chicago`,
`lisbon`) and press Enter, select the zone, and **Use this zone**:
the top bar's clock and every date and time on the desktop are that
zone's at once, and at each sign-in from then on. An administrator
also sees **Make it the system default**, the zone for anyone who
has chosen none.

A zone is a place, not a number of hours. Where clocks go forward
and back with the seasons the system knows the dates, so there is
nothing to change twice a year. The zones come from the IANA time
zone database, the one every other system uses.

Not there yet: the list is by zone name only, so a town that is not
a zone's own name is not found by typing it; file dates in the
shell are in UTC, as is what the serial shell shows (its `date`),
though the log's times on the serial console are in the system's
zone; and newer zone data arrives with a newer system, not on its
own. Before anyone signs in, the sign-in screen's clock is in the
system's zone and language.

### Pictures

Open a PNG, a JPEG or a GIF in Files (double-click it, or select it
and press Enter) and it is shown in Pictures, whole. **Larger** and
**Smaller** change its size, **Whole** goes back, and while it is
larger than the window the four direction buttons move the view over
it. The line below says its name, size in pixels, kind and size on
disk.

Pictures is handed the one file you opened, to read. It cannot see
the folder the file is in or anything else of yours, and it has no
network: decoding a file from anywhere is the riskiest thing a
desktop does with one, so the program that does it holds nothing
else.

Not there yet: a picture is opened from Files only (Pictures has no
Open of its own); there is no next or previous picture, no dragging
to move the view, no rotating and no printing; an animated GIF shows
its first frame; a picture of more than about twelve megapixels, or a
file over 48 MB, is refused with a sentence saying so.

An application that is running has a lit pill on the dock; clicking
the pill brings its window forward, or back from minimized. Clicking
it while the window is already in front minimizes it.

## Windows

The three dots at a window's top left are close (red), minimize
(yellow) and maximize (green). Drag a window by its title bar. Dragged
to the left or right edge of the screen and let go, it takes that half;
dragged to the top, it is maximized. Double-click the title bar to
maximize a window, and again to put it back. The menus in the top bar
belong to the window that has the keyboard, and change as you switch.

Some applications put what says where you are in the title bar
itself, beside the three dots, where the window's name would be:
Settings and the Clock their tabs, Files the path of the folder you
are in, the Editor its documents' tabs. The window is then a row
shorter. The top bar and the dock still show the application's name.
The empty part of the title bar still moves the window and maximizes
it on a double-click. Settings has too many tabs for its title bar at
large text sizes; there they make a row of their own under the title,
as before. A narrow Files window shows "…" for the first folders of a
long path. The sign-in screen and the passphrase form never have
anything but their own title in the title bar.

## Keys

`Cmd` below is the key with the Windows or Command symbol.

| Keys | What they do |
|---|---|
| `Alt`+`Tab` | The next window, brought to the front; brings back a minimized one. Windows are taken in the order they opened, not the order last used. |
| `Cmd`+`Space` | The list of applications. |
| `F10` | Move to the menu bar; arrows and `Enter` from there. |
| `Cmd`+`W` | Close the window. |
| `Cmd`+`C`, `X`, `V` | Copy, cut, paste. |
| `Cmd`+`A` | Select all. |
| `Cmd`+`Z`, `Shift`+`Cmd`+`Z` | Undo, redo. |
| `Cmd`+`N`, `O`, `S` | New, open, save a document. `Shift`+`Cmd`+`S` saves under a new name. In Files, `Shift`+`Cmd`+`N` is a new folder. |
| `Cmd`+`F` | Find. `Alt`+`Cmd`+`F` replaces. |
| `Ctrl`+`Tab`, `Shift`+`Ctrl`+`Tab` | The next and previous tab. |
| `Tab`, `Shift`+`Tab` | The next and previous control in a window. |
| `Alt`+`Left`, `Alt`+`Right` (or `Ctrl`+) | In a text field, a word back, a word on. |
| `Ctrl`+`W`, `Alt`+`Backspace`, `Alt`+`D` | In a text field, cut the word before, the word after. |

A key held down repeats after a moment.

## Saving and opening files

Open and Save are one dialog, run as its own program. It shows your
files; the application that asked gets back only the one document you
chose. In the Save dialog, **New Folder** turns the name field into
the folder's name: type it and press `Enter`, and the dialog is inside
the new folder with your file's name back in the field.

Your files are in your home, which is encrypted under a key your
passphrase unlocks. Other users cannot read it, and neither can the
system while you are signed out.

## The terminal

The Terminal runs `msh`. `help` there lists the commands and these
pages; `help desktop` is this one.

| Do this | To |
|---|---|
| Turn the mouse wheel, or `PageUp` / `PageDown` | Scroll back through what was printed. Typing returns to the bottom. |
| Drag across text | Select it; it is copied when you let go. |
| Middle-click | Paste. |
| `Ctrl`+`R` | Search the commands you have typed before. Type to narrow, arrows to choose, `Enter` to take one, `Ctrl`+`G` to cancel. |
| `Tab` | Complete a command or a file's name. |
| `Ctrl`+`W`, `Alt`+`Backspace`; `Alt`+`D` | Cut the word before the cursor; the word after. |
| `Ctrl`+`Left`/`Right`, `Alt`+`B`/`F` | Move by words. `Ctrl`+`A`/`E`, `Home`/`End`: the start, the end. |
| `Ctrl`+`U`, `Ctrl`+`K`, `Ctrl`+`Y` | Cut to the start, to the end; put back what was cut. |
| `data/test.msh`, `./x.msh WORDS` | Run a script of yours as a program (as `run mshrun`). |

The prompt's editing keys are listed in full under [msh at the
prompt](msh-shell.md#the-line-editor).

See [the shell](shell.md) for the language.

A script you run here can leave you a notice (`notice-send`), or ask
you something and wait (`notice-ask`); the notice says it came from
the Terminal. See [Notices](notices.md).

A command you type that takes ten seconds or more, and ends while you
are in another window, leaves a notice of its own: "Finished: " and the
command, how long it took, and the error if it failed. Click it to come
back. If you are watching the Terminal, there is none. The time is in
Settings → Notifications.

## Known limits

- The pause before a held key repeats, and its rate, are fixed.
- `Escape` leaves the history search only when the next key is
  pressed; `Ctrl`+`G` leaves at once.
- A program that draws on the whole terminal by row and column (a
  full-screen editor in the terminal) does not work; the Editor
  application is the editor.
- A window is not resized by dragging its edge: it is the size it
  opens at, half the screen, or all of it.
- There is no Help window yet: these pages are read in the Terminal
  with `help`, or on the site.
- A mouse that reports only movement and buttons in its simplest mode
  has no wheel here.
- On a Raspberry Pi the screen is 1920×1080 whatever the monitor.
- Everything is drawn by the processor; there is no graphics card
  driver. Booting with `debug=gfx` on the command line makes the
  compositor and every window say what each burst of drawing cost
  (`gfx: burst` and `wf: frame` lines in Logs), and the compositor check
  after each burst that nothing on the screen was left stale
  (`gfx: verify clean`).

## Dig deeper

- [Users and sessions](users.md): what signing in does.
- [Filesystems and views](filesystem.md): what a program can and
  cannot see of your files.
- [The web](web.md): how a page is confined.
- [The shell](shell.md): the language the Terminal speaks.
