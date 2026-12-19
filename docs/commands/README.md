# Commands

Every command msh can run, each with a page of its own. Inside
moss, `help NAME` shows the same page.

A command is not part of the language. It is supplied by the
program running the script, and stands on something that program
was given: a view of the filesystem, a network view, a display. A
script run without it does not have the command. Each page says
what its command needs.

What a command takes and answers is its **signature**, shown on
its page as the interpreter checks it: arguments in brackets (a
`?` marks one that may be left out), what it takes from a pipe
as `(input: ...)`, and what it answers after `->`. The shapes
are explained in [Shapes](../msh-shapes.md).

This page is made from the others by `zig build cmdref`.

## The language's own

Part of msh itself: they work anywhere a script runs, and reach nothing outside it. [The msh language](../msh.md) is the guide to them.

| Command | What it does |
|---|---|
| [`all`](all.md) | Whether a function is true of every item. |
| [`any`](any.md) | Whether a function is true of at least one item. |
| [`bits`](bits.md) | Bytes, or one int, cut into fields by their widths in bits. |
| [`ceil`](ceil.md) | Round a number up. |
| [`check`](check.md) | Test a value against a shape. |
| [`chunk`](chunk.md) | The items of a list, so many at a time. |
| [`collect`](collect.md) | A list of results as one result. |
| [`each`](each.md) | Does something for every item, and answers nothing. |
| [`eager`](eager.md) | Has a list made now, all of it, and passes it on. |
| [`echo`](echo.md) | Join its arguments into one string, with spaces between. |
| [`err`](err.md) | Make a result that says something failed, and why. |
| [`filter`](filter.md) | Keep the items for which a function is true. |
| [`find`](find.md) | The first item for which a function is true. |
| [`first`](first.md) | The first item of a list, or the first few. |
| [`float`](float.md) | Make a number with a fraction of a string or an int. |
| [`floor`](floor.md) | Round a number down. |
| [`from-bits`](from-bits.md) | Fields of given widths, packed into bytes. |
| [`from-bytes`](from-bytes.md) | Read bytes as text. |
| [`from-data`](from-data.md) | Read a value from text in the language's own notation. |
| [`from-json`](from-json.md) | Read a value from JSON. |
| [`get`](get.md) | Take one field of a record, or one column of a table. |
| [`group-by`](group-by.md) | The rows that share a column's value, together. |
| [`int`](int.md) | Make a whole number of a string or a float. |
| [`join`](join.md) | Make one string of a list of strings. |
| [`keys`](keys.md) | The field names of a record, or the column names of a table. |
| [`last`](last.md) | The last item of a list, or the last few. |
| [`len`](len.md) | Count the characters of a string or the items of a list. |
| [`lines`](lines.md) | Cut a string into its lines. |
| [`map`](map.md) | Make a new list by doing something to every item. |
| [`merge`](merge.md) | Lay one record's fields over another's. |
| [`ok`](ok.md) | Make a result that says something worked. |
| [`range`](range.md) | The whole numbers from one up to, not including, another, or from one on without end. |
| [`reduce`](reduce.md) | Work a list down to one value. |
| [`reverse`](reverse.md) | The same items, last first. |
| [`round`](round.md) | Round a number to the nearest whole number. |
| [`select`](select.md) | Keep only the named columns of a table, or fields of a record. |
| [`signature`](signature.md) | Show what a command takes and answers. |
| [`skip-while`](skip-while.md) | The items from the first that fails a test. |
| [`sort`](sort.md) | A list's items in order, smallest first. |
| [`sort-by`](sort-by.md) | Put a table's rows in the order of one column. |
| [`split`](split.md) | Cut a string at each separator. |
| [`str`](str.md) | Write any value as a string. |
| [`take-while`](take-while.md) | The items up to the first that fails a test. |
| [`to-bytes`](to-bytes.md) | Turn a string, or a list of ints, into bytes. |
| [`to-data`](to-data.md) | Write a value as text in the language's own notation. |
| [`to-ints`](to-ints.md) | Bytes as a list of ints. |
| [`to-json`](to-json.md) | Write a value as JSON. |
| [`type`](type.md) | Name the type of a value. |
| [`uniq`](uniq.md) | Each item once. |
| [`use`](use.md) | Read a module: a file of definitions, as a record. |
| [`where`](where.md) | Keep the items for which a condition is true. |

## The shell

Answered by the interactive shell itself: help, what is running, programs, and sharing between users.

| Command | What it does |
|---|---|
| [`accept-share`](accept-share.md) | Take a share another user offered and mount it as @NAME. |
| [`bench`](bench.md) | Measure this machine and print one line a result. |
| [`clear`](clear.md) | Clear the terminal. |
| [`exit`](exit.md) | Leave the shell. |
| [`help`](help.md) | List the commands, or show a page of the documentation. |
| [`install`](install.md) | Copy a program or module from the system store into your own. |
| [`limits`](limits.md) | This shell's bounds on one line, and a change to them. |
| [`mem`](mem.md) | Report free and total memory, cores and uptime. |
| [`nodes`](nodes.md) | List the machines in the fabric. |
| [`ps`](ps.md) | List the running domains, as a table. |
| [`rand`](rand.md) | Answer 16 random bytes as 32 hex digits. |
| [`rspawn`](rspawn.md) | Start a program on another node of the fabric and call it once. |
| [`run`](run.md) | Run a program from a store in its own domain and answer its value. |
| [`share`](share.md) | Offer another user a view of a folder or file in your home. |
| [`shares`](shares.md) | List the shares you offered and the ones offered to you. |
| [`start`](start.md) | Start a service by its unit name. |
| [`stop`](stop.md) | Stop a service and keep it from being restarted. |
| [`svc`](svc.md) | List the units init knows, as a table. |
| [`unshare`](unshare.md) | Withdraw a share you offered. |

## Files

The filesystem, through the view of it the program was given.

| Command | What it does |
|---|---|
| [`append`](append.md) | Add text at the end of a file. |
| [`cat`](cat.md) | Read a whole file as text. |
| [`df`](df.md) | Say how full the volume is and how it is kept. |
| [`digest`](digest.md) | Say how large a file is and what its SHA-256 is. |
| [`edit-file`](edit-file.md) | Open a file in the Editor application. |
| [`fmt-size`](fmt-size.md) | Write a number of bytes the way a person reads a size. |
| [`fs-compression`](fs-compression.md) | Show or set how the volume compresses new writes. |
| [`fs-derive`](fs-derive.md) | Narrow this program's view to one folder. |
| [`fs-derived`](fs-derived.md) | Count the narrowed views now stacked. |
| [`fs-leave`](fs-leave.md) | Give up the newest narrowed view and go back one. |
| [`fs-parent`](fs-parent.md) | Give the path of the folder that holds a path. |
| [`fs-rows`](fs-rows.md) | List a folder as rows ready for a window's list. |
| [`ln`](ln.md) | Make a symbolic link. |
| [`ls`](ls.md) | List what a folder holds, as a table. |
| [`mkdir`](mkdir.md) | Make a folder. |
| [`module`](module.md) | Find the text of a module by path or by name. |
| [`mv`](mv.md) | Rename or move a file, a link or a folder. |
| [`open`](open.md) | Read a whole file as text. |
| [`read-lines`](read-lines.md) | A file's lines, read as they are asked for and never all at once. |
| [`readlink`](readlink.md) | Say what a symbolic link names. |
| [`recompress`](recompress.md) | Store a file or a tree again under the present compression. |
| [`rm`](rm.md) | Remove a file, a link or an empty folder. |
| [`save`](save.md) | Write a pipeline's value, or a given text, to a file. |
| [`source`](source.md) | Run a script file in the present session. |
| [`stat`](stat.md) | Describe one file, folder or link. |
| [`sync`](sync.md) | Have everything written so far put on the disk. |
| [`tree`](tree.md) | Draw a folder and everything under it as text. |
| [`view-file`](view-file.md) | Open a picture in the Pictures application. |
| [`write`](write.md) | Put text in a file, replacing what it held. |

## The system

The machine: time, sensors, firmware, USB, power.

| Command | What it does |
|---|---|
| [`burn`](burn.md) | Keep processor cores busy for a number of seconds. |
| [`cpu`](cpu.md) | Report the processor's clock, voltage and throttling. |
| [`date`](date.md) | Tell the date and time, as a record. |
| [`log`](log.md) | Write a line to the system log. |
| [`now`](now.md) | Tell the milliseconds since the machine started. |
| [`screen`](screen.md) | Describe the firmware's frame buffer. |
| [`sensors`](sensors.md) | Read the machine's sensors, as a table. |
| [`sleep`](sleep.md) | Wait for a number of milliseconds. |
| [`usb`](usb.md) | List the USB devices plugged in, as a table. |
| [`usb-ports`](usb-ports.md) | List every port of the USB controllers, as a table. |
| [`usb-tally`](usb-tally.md) | Show how each USB controller's driver has been woken. |

## Programs, units and updates

Starting and talking to other programs, the system's units, installing and updating.

| Command | What it does |
|---|---|
| [`await`](await.md) | Wait for a dispatched worker and take its answer. |
| [`boot-flags`](boot-flags.md) | Show the flags set in the boot's arguments. |
| [`boot-flags-next`](boot-flags-next.md) | Set the boot flags for the next boot only. |
| [`boot-flags-set`](boot-flags-set.md) | Set the boot flags for every boot from the next. |
| [`browse-rows`](browse-rows.md) | List a folder on another node, as rows for a list widget. |
| [`build-info`](build-info.md) | Tell which build of the system is running. |
| [`call`](call.md) | Send a value to a worker or service and wait for the answer. |
| [`confirm`](confirm.md) | Ask the person at the console a yes or no question. |
| [`dial`](dial.md) | Start a service unit through init and get a handle to call it. |
| [`disks`](disks.md) | List the machine's disks and their partitions. |
| [`dispatch`](dispatch.md) | Start a worker on a value without waiting for it. |
| [`domain-rows`](domain-rows.md) | Every domain on the machine, as rows for a list widget. |
| [`launch`](launch.md) | Start a unit through init and let go of it. |
| [`log-boots`](log-boots.md) | The boots whose log the system kept. |
| [`log-forget`](log-forget.md) | Delete a kept boot's log from the disk. |
| [`log-limits`](log-limits.md) | How much of the machine's log is kept on the disk, and by what limits. |
| [`log-limits-set`](log-limits-set.md) | Change how much of the machine's log is kept. |
| [`log-rows`](log-rows.md) | The machine's log, as rows for a list widget. |
| [`log-save`](log-save.md) | Save a boot's log where the user chooses, however large it is. |
| [`log-text`](log-text.md) | The newest lines of a boot's log, as one text. |
| [`lookup`](lookup.md) | Get a handle to a service a node has published. |
| [`machine-launch`](machine-launch.md) | Start one of the machine's units through the machine's init. |
| [`machine-unit-stop`](machine-unit-stop.md) | Stop one of the machine's units. |
| [`machine-unit-up`](machine-unit-up.md) | Say whether one of the machine's units is up. |
| [`net-rows`](net-rows.md) | The reachable peers on the fabric, as rows for a list widget. |
| [`node-rows`](node-rows.md) | Every node of the fabric, as rows for a list widget. |
| [`note`](note.md) | Show a line to the person watching, now. |
| [`notify`](notify.md) | Ring a signal that a node has published. |
| [`power`](power.md) | Shut the machine down or restart it. |
| [`publish`](publish.md) | Offer a worker or a signal to the fabric under a name. |
| [`race`](race.md) | Wait for the first of several dispatched workers to finish. |
| [`serve`](serve.md) | Accept connections and give each to a fresh worker. |
| [`signal`](signal.md) | Make a signal: something a script can wait on. |
| [`spawn`](spawn.md) | Start a worker: a block running in a domain of its own. |
| [`sys-stats`](sys-stats.md) | The machine's memory, cores, load and uptime, as a record. |
| [`sysinstall`](sysinstall.md) | Install this system onto another disk, or show the plan. |
| [`unit-grants`](unit-grants.md) | Say what each program of this session was granted and given. |
| [`unit-rows`](unit-rows.md) | The units init supervises, as rows for a list widget. |
| [`unit-stop`](unit-stop.md) | Ask init to stop a unit. |
| [`unit-up`](unit-up.md) | Say whether init has a unit up. |
| [`update-apply`](update-apply.md) | Have the update service apply the update in a folder. |
| [`update-digest`](update-digest.md) | The size and SHA-256 of a file, as the update service reads it. |
| [`update-due`](update-due.md) | Whether an automatic update check is due: at most one a day. |
| [`update-verify`](update-verify.md) | Ask the update service whether it would take an update. |
| [`wait`](wait.md) | Block until a signal is rung. |

## The network

Sockets, names, interfaces and Wi-Fi, through the network view the program was given.

| Command | What it does |
|---|---|
| [`accept-connection`](accept-connection.md) | Take the next connection that arrived at a listener. |
| [`close`](close.md) | Close a socket, a listener or another handle. |
| [`connect`](connect.md) | Open a TCP connection to a host and port. |
| [`listen`](listen.md) | Listen for TCP connections on a port. |
| [`net-admin`](net-admin.md) | Say whether this program may configure the network. |
| [`net-configure`](net-configure.md) | Set how one network interface gets its addresses. |
| [`net-ifaces`](net-ifaces.md) | List the network interfaces and their addresses. |
| [`net-resolver`](net-resolver.md) | Whose resolvers name resolution asks, and the filtering ones on offer. |
| [`net-resolver-set`](net-resolver-set.md) | Choose whose resolvers the machine asks, for everyone, at once. |
| [`recv`](recv.md) | Wait for bytes from a connection. |
| [`recv-bytes`](recv-bytes.md) | A connection's bytes, one at a time, as they are asked for. |
| [`recv-lines`](recv-lines.md) | A connection's lines, as they arrive and as they are asked for. |
| [`resolve`](resolve.md) | Look up the addresses of a name. |
| [`send`](send.md) | Send text or bytes on a connection. |
| [`status`](status.md) | Say what state a socket or listener is in. |
| [`udp-bind`](udp-bind.md) | Open a UDP socket on a port. |
| [`udp-recv`](udp-recv.md) | Wait for the next datagram on a UDP socket. |
| [`udp-send`](udp-send.md) | Send one datagram from a UDP socket. |
| [`wifi`](wifi.md) | Show the state of the wireless connection. |
| [`wifi-forget`](wifi-forget.md) | Remove a network from the saved list. |
| [`wifi-heard`](wifi-heard.md) | List what the last scan heard, without scanning again. |
| [`wifi-join`](wifi-join.md) | Join a wireless network and wait for the outcome. |
| [`wifi-leave`](wifi-leave.md) | Leave the wireless network joined now. |
| [`wifi-saved`](wifi-saved.md) | List the wireless networks this machine joins by itself. |
| [`wifi-scan`](wifi-scan.md) | Look for wireless networks in range. |
| [`wifi-tally`](wifi-tally.md) | Show how the wireless card is driven and what it counted. |

## TLS

Encrypted connections.

| Command | What it does |
|---|---|
| [`tls-connect`](tls-connect.md) | Open a TLS connection to a host and port. |
| [`tls-listen`](tls-listen.md) | Listen for TLS connections on a port. |

## HTTP

Fetching from and serving the web.

| Command | What it does |
|---|---|
| [`fetch`](fetch.md) | Make an HTTP or HTTPS request and answer the response. |
| [`http-read`](http-read.md) | Read one HTTP request from a connection. |
| [`http-serve`](http-serve.md) | Serve HTTP on a listener, answering with a function. |
| [`http-write`](http-write.md) | Write an HTTP response to a connection. |

## The fabric

Other moss machines pooled with this one.

| Command | What it does |
|---|---|
| [`remote`](remote.md) | Run a function on another node of the fabric. |

## Web pages

Reading HTML, and rendering a page in a sandbox.

| Command | What it does |
|---|---|
| [`css-parse`](css-parse.md) | Parse a stylesheet into a list of rules. |
| [`history-line`](history-line.md) | Write one line of the browser's history file. |
| [`history-read`](history-read.md) | Fold the browser's history file into one row a page, the most used first. |
| [`history-write`](history-write.md) | Write the browser's history whole, a line a page. |
| [`html-parse`](html-parse.md) | Parse HTML into a tree of records. |
| [`html-select`](html-select.md) | Find the elements a CSS selector matches. |
| [`html-style`](html-style.md) | Compute the CSS style of the elements a selector matches. |
| [`html-text`](html-text.md) | Take the readable text out of HTML. |
| [`search-engine-check`](search-engine-check.md) | Check a custom search engine's template before it is kept. |
| [`url-search`](url-search.md) | Make a search engine's query URL from its template and the words. |
| [`url-shown`](url-shown.md) | Say how an address is shown: who it talks to, and how safely. |
| [`url-suggest`](url-suggest.md) | Suggest pages from the history and the bookmarks for what is being typed. |
| [`url-typed`](url-typed.md) | Say whether text typed in an address field is an address or a search. |
| [`web-agent`](web-agent.md) | Say who the browser tells sites it is. |
| [`web-render`](web-render.md) | Load a web page, run its scripts, and answer its document. |

## JavaScript

Running a script in a sandbox.

| Command | What it does |
|---|---|
| [`js-run`](js-run.md) | Run a JavaScript program and answer what it made. |

## Windows and the display

For a script that has a display: a window from a description, and the screen.

| Command | What it does |
|---|---|
| [`appearance`](appearance.md) | Report the theme, contrast and colours now in effect. |
| [`apps`](apps.md) | List the session's applications. |
| [`copy-text`](copy-text.md) | Put text on the clipboard. |
| [`display-confirm`](display-confirm.md) | Keep the resolution being previewed. |
| [`display-info`](display-info.md) | Describe the display and its current resolution. |
| [`display-modes`](display-modes.md) | List the resolutions the display offers. |
| [`display-preview`](display-preview.md) | Switch the display to a resolution for 15 seconds. |
| [`display-revert`](display-revert.md) | Give up a previewed resolution and go back. |
| [`download-cancel`](download-cancel.md) | Stop a download that is under way. |
| [`download-start`](download-start.md) | Start a download beside the window: the Save dialog, then the bytes. |
| [`gui`](gui.md) | Open a window described by a state, a view and an update. |
| [`keyboard-seat`](keyboard-seat.md) | Whether the seat's keyboard types, as the display knows it. |
| [`page-info`](page-info.md) | Report the memory and state of a page in a window. |
| [`picture-info`](picture-info.md) | Tell what picture this program was last handed. |
| [`quit-window`](quit-window.md) | Ask a running window to close itself. |
| [`restore-window`](restore-window.md) | Bring a running window forward by its title. |
| [`sessionfont`](sessionfont.md) | Set or clear the session's font and appearance layer. |
| [`site-data`](site-data.md) | List the sites that keep storage or cookies with this window's pages. |
| [`site-data-clear`](site-data-clear.md) | Clear what a site, or every site, keeps with this window's pages. |
| [`toggle-window`](toggle-window.md) | Show, raise or hide a running window by its title. |

## Documents

The Open and Save dialogs.

| Command | What it does |
|---|---|
| [`save-as`](save-as.md) | Ask the user where to save some data, and save it there. |

## Help

For the Help application: the documentation that ships with the system.

| Command | What it does |
|---|---|
| [`help-page-of`](help-page-of.md) | Tell which documentation page an address in Help is. |
| [`help-pages`](help-pages.md) | List the pages of the documentation that ships with the system. |
| [`help-search`](help-search.md) | Find the documentation pages that say a phrase. |

## Arithmetic

Sums worked out exactly, with fractions of whole numbers of any size and no rounding on the way, and exact numbers for a script. [Exact arithmetic](../arithmetic.md) is the guide to them.

| Command | What it does |
|---|---|
| [`calc`](calc.md) | Work a sum out, exactly. |
| [`calc-back`](calc-back.md) | Take the last character off a sum. |
| [`exact`](exact.md) | Make an exact number. |
| [`exact-abs`](exact-abs.md) | The size of an exact number, without its sign. |
| [`exact-acos`](exact-acos.md) | The angle whose cosine is an exact number, in radians. |
| [`exact-asin`](exact-asin.md) | The angle whose sine is an exact number, in radians. |
| [`exact-atan`](exact-atan.md) | The angle whose tangent is an exact number, in radians. |
| [`exact-cos`](exact-cos.md) | The cosine of an exact number of radians. |
| [`exact-exp`](exact-exp.md) | `e` to the power of an exact number. |
| [`exact-ln`](exact-ln.md) | The natural logarithm of an exact number. |
| [`exact-log`](exact-log.md) | The logarithm to the base 10 of an exact number. |
| [`exact-pow`](exact-pow.md) | One exact number to the power of another. |
| [`exact-sin`](exact-sin.md) | The sine of an exact number of radians. |
| [`exact-sqrt`](exact-sqrt.md) | The square root of an exact number, exactly. |
| [`exact-tan`](exact-tan.md) | The tangent of an exact number of radians. |
| [`exact-write`](exact-write.md) | Write an exact number in decimal, to as many figures as asked. |

## Users

The machine's accounts, from a session: an administrator's may add, change and remove users; anyone's may list itself and change its own passphrase.

| Command | What it does |
|---|---|
| [`passwd`](passwd.md) | Change your own passphrase. |
| [`user-add`](user-add.md) | Make another user of this machine. |
| [`user-admin`](user-admin.md) | Make a user an administrator, or stop them being one. |
| [`user-limit`](user-limit.md) | Set how large a user's home may grow. |
| [`user-list`](user-list.md) | List the users of this machine. |
| [`user-remove`](user-remove.md) | Remove a user and everything in their home. |

## Accounts and sessions

For the login screen and the first-boot setup: signing in and making the first account.

| Command | What it does |
|---|---|
| [`enroll`](enroll.md) | Make the machine's first user, an administrator. |
| [`enrolled`](enrolled.md) | Say whether this machine has any user yet. |
| [`login`](login.md) | Sign a user in and run their session until it ends. |
| [`login-start`](login-start.md) | Sign a user in and answer as soon as their session is open. |
| [`login-wait`](login-wait.md) | Wait for a session that login-start opened to end. |

## System settings

The system's layer of settings.

| Command | What it does |
|---|---|
| [`sysconf-admin`](sysconf-admin.md) | Say whether this program may change the system's settings. |
| [`sysconf-read`](sysconf-read.md) | Read one of the system's settings files as text. |
| [`sysconf-write`](sysconf-write.md) | Replace one of the system's settings files. |

## Language and region

Numbers, dates and money written the way a locale writes them.

| Command | What it does |
|---|---|
| [`fmt-date`](fmt-date.md) | Write a date, today's or an instant's, the way a locale writes it. |
| [`fmt-int`](fmt-int.md) | Write a whole number the way a locale writes it. |
| [`fmt-money`](fmt-money.md) | Write an amount of money the way a locale writes it. |
| [`fmt-number`](fmt-number.md) | Write a number the way a locale writes it. |
| [`fmt-time`](fmt-time.md) | Write the time of day, now or at an instant, the way a locale writes it. |
| [`locale-default`](locale-default.md) | Tell the session's current locale. |
| [`locales`](locales.md) | List the locales the system has data for. |
| [`month-of`](month-of.md) | Lay a month out the way a calendar shows it. |
| [`sessionlocale`](sessionlocale.md) | Set the locale the whole session formats with. |
| [`sessionzone`](sessionzone.md) | Set the time zone the whole session shows dates and times in. |
| [`time-now`](time-now.md) | Tell the date and time in the session's time zone. |
| [`timezones`](timezones.md) | List the time zones the system knows. |

## Keyboard

The session's keyboard layouts, repeat, Compose key and accessibility filters.

| Command | What it does |
|---|---|
| [`keyboard-layouts`](keyboard-layouts.md) | Every keyboard layout the system has, by name and label. |
| [`keyboard-select`](keyboard-select.md) | Type with another of the session's layouts. |
| [`keyboard-state`](keyboard-state.md) | What the keyboard types with now. |
| [`sessionkeyboard`](sessionkeyboard.md) | Set the session's keyboard: its layouts, repeat, Compose key and filters. |

## Notices

Notices to the user, through the session's notice service: posting and waiting for an answer, the control end the top bar holds, and the preferences end Settings holds. [Notices](../notices.md) is the guide to them.

| Command | What it does |
|---|---|
| [`hub-export`](hub-export.md) | What this machine shares with the nodes that follow it. |
| [`hub-follow`](hub-follow.md) | Follow another node's machine notices, or change how they are followed. |
| [`hub-follows`](hub-follows.md) | The nodes this machine follows, how each is doing, and what it exports. |
| [`hub-rows`](hub-rows.md) | The machine notices this program's end of the hub sees. |
| [`hub-send`](hub-send.md) | Post a machine notice: a fact a system unit owns, for the people |
| [`hub-unfollow`](hub-unfollow.md) | Follow a node's machine notices no more. |
| [`hub-withdraw`](hub-withdraw.md) | Take back a machine notice: the condition it told of has ended. |
| [`notice-ask`](notice-ask.md) | Show the user a notice with buttons, and wait for one to be pressed. |
| [`notice-at`](notice-at.md) | Set a notice to appear at a time of day, once or again and again. |
| [`notice-cancel`](notice-cancel.md) | Take back a notice set for later, before it appears. |
| [`notice-changes`](notice-changes.md) | How many notices there are and are unread, and whether anything changed. |
| [`notice-clear`](notice-clear.md) | Take this program's notices out of the list. |
| [`notice-dismiss`](notice-dismiss.md) | Close a notice without answering it. |
| [`notice-dismiss-all`](notice-dismiss-all.md) | Clear every notice in the session's list. |
| [`notice-enable`](notice-enable.md) | Switch a notice set for later on or off, keeping it. |
| [`notice-in`](notice-in.md) | Set a notice to appear after a wait, even if this program has exited by then. |
| [`notice-list`](notice-list.md) | The notices this program posted that are still in the list. |
| [`notice-mute`](notice-mute.md) | Keep one source's notices quiet. |
| [`notice-prefs`](notice-prefs.md) | The notice service's preferences: do not disturb, and the muted sources. |
| [`notice-press`](notice-press.md) | Press a button on a notice, as the user does. |
| [`notice-quiet`](notice-quiet.md) | Turn do not disturb on or off. |
| [`notice-rows`](notice-rows.md) | Every notice in the session's list: what the top bar draws. |
| [`notice-scheduled`](notice-scheduled.md) | The notices waiting for their time. |
| [`notice-seen`](notice-seen.md) | Mark notices read. |
| [`notice-send`](notice-send.md) | Show the user a notice: a title, a body, and what else it carries. |
| [`notice-sources`](notice-sources.md) | The programs the notice service knows, and how many notices each has. |
| [`notice-unmute`](notice-unmute.md) | Let a muted source's notices show again. |

## Known-bad sites

The machine's lists of known-bad sites, through the list service: asking whether a host or URL is on one, the lists' state, and on the control end an administrator holds, turning lists on and off, adding one's own and updating now. [Known-bad sites](../sitecheck.md) is the guide to them.

| Command | What it does |
|---|---|
| [`site-check`](site-check.md) | Ask whether a site is on one of the machine's lists of known-bad sites. |
| [`site-list-add`](site-list-add.md) | Add a list of known-bad sites of your own, by its URL. |
| [`site-list-enable`](site-list-enable.md) | Turn one of the machine's lists of known-bad sites on or off. |
| [`site-list-remove`](site-list-remove.md) | Remove a list of known-bad sites an administrator added. |
| [`site-lists`](site-lists.md) | The machine's lists of known-bad sites, each with its state. |
| [`site-lists-update`](site-lists-update.md) | Fetch one list of known-bad sites now, or every one that is on. |

## Updating and restarting

Functions the system shell defines when it starts (boot/conf/msh/update.msh), built on the commands above.

| Command | What it does |
|---|---|
| [`restart-with`](restart-with.md) | Restart once with different boot flags. |
| [`update`](update.md) | Bring this system up to date from the update server, after asking. |
| [`update-check`](update-check.md) | Say whether the update server has something newer. |
| [`update-now`](update-now.md) | Install what the update server has without asking. |
| [`update-server`](update-server.md) | Set the server updates are fetched from. |
