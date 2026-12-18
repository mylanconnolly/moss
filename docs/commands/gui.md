# gui

Open a window described by a state, a view and an update.

```sig
gui [spec: record] (input?: record)
    -> any
```

`gui` runs a window. The script gives it a starting state and two
functions. `view` takes the state and answers a tree of records that
says what the window shows. `update` takes the state and an event and
answers the next state. The runtime draws the tree, handles the
keyboard and the pointer, and calls `update` then `view` again each
time something fires. The script never loops and never draws.

The command waits for as long as the window is open. It ends when
`update` answers a state whose `done` field is true, or when the
window's close button is pressed.

A state whose `again` field is true is not waited on. The window is
drawn as that state has it, and `update` is called at once with
`{ id: "again" }`. A script does a long thing in steps this way, each
step answering a state that says what the next will do, so the window
has said "Fetching…" before the fetch begins. The script must answer
`again: false` when it is finished, or it never waits for the person
again. What was typed or clicked into the window while it ran is
dropped when it is finished, not handed to what it shows then: a
sign-in form that said "Checking…" does not find the keys pressed
meanwhile in its next passphrase field. A step should show that it
takes no input (its fields and buttons `disabled`).

Tab moves the focus between widgets and Enter fires the focused one.
A click focuses the widget under it and fires it. Text typed into a
field stays with the runtime and reaches the script in the `fields`
of the next button event, with `carets`: each field's text cut where
its caret is, `{ before, selected, after }`, so a key on a keypad can
write where the caret is (`before + key + after`).

A field with `focus: true` holds the keyboard. The window opens with
it focused, and every event, and the window coming back to the front,
gives the focus back to it; a button or a switch clicked fires
without taking the focus from it. A calculator's display is the one
place typing goes, whatever key was clicked last. The runtime keeps fixed tables for widget
state (fields, lists, scroll areas, tab strips); when a view needs
more than a table holds, `gui` stops with an error and the log names
the table.

## The spec record

Only `view` and `update` are required.

| Key | |
|---|---|
| `view` | A function of one argument, the state. It answers the widget tree. Required. |
| `update` | A function of two arguments, the state and an event. It answers the next state. Required. |
| `init` | The starting state. Left out, the state starts as nothing. |
| `title` | The window's title. It is also the name `restore-window`, `toggle-window` and `quit-window` find the window by. |
| `width` | The window's width in pixels, 200 or more, and never wider than the display. Left out, a default width. The height follows the content. |
| `at` | A record `{ x, y }`: where to put the window. Left out, it is centred. |
| `tick` | Milliseconds between timed redraws, or `true` for 1000. On a tick `view` is called again with the same state; `update` is not called. Left out, no timer. |
| `storage` | A folder of this program's view where the `page` leaves' `localStorage` is kept, one file per site, so a page's storage is there the next time. Left out, it is kept in memory only, while the program runs. The browser names `storage` (its view is its own folder). |
| `trusted` | `true` makes the window the login surface. The program must hold the token for it; if the compositor refuses, `gui` stops with an error. |
| `isolate` | `true` runs `update` in a worker domain, so a fault in it does not end the window. It needs a spawner; without one `update` runs in this program as usual. |
| `node` | A fabric node's number: run `view` and `update` there, with this program only drawing. It needs the fabric; if the node cannot be reached the app runs here. |
| `menus` | The window's menus in the top bar: a record whose keys are menu titles and whose values are lists of items `{ text, id }`, with `"-"` for a rule and `items` for a nested menu. An item may carry `disabled` and `shortcut`. Choosing one fires `{ id }`. The string `"files"` asks for the file manager's menus instead. |
| `bindings` | For the `"files"` menus: a record naming the event or widget id behind each item, from `up`, `lock`, `leave`, `refresh`, `home`, `open`, `location`, `new_folder`, `rename` and `delete`. An item with no binding is disabled. Their keys fire the same ids: Shift Cmd N (`new_folder`); and, while no field has the keyboard and no `dialog` is up, F2 (`rename`), Delete (`delete`), and Backspace or Alt Up (`up`). |
| `bar` | `true` runs the resident top bar instead of a window. Its view answers `{ left, right }`, each a list of `{ kind: "menu", id, title, items }`, `{ kind: "label", text }` and `{ kind: "button", id, text }`. A chosen menu item fires `{ menu, item }`; a pressed button fires the same with its `id` as both. |
| `dock` | `true` runs the resident dock instead of a window. Its view answers `{ items: [{ title, unit, running }] }` and a click fires `{ item, unit, title }`. |
| `dismissible` | Read with `dock`. |
| `trace_input` | `true` writes a line to the log each time handled input has been drawn. |

## Widgets

A widget is a record with a `kind`. Containers hold other widgets;
the rest are leaves. A record with `children` and no known `kind` is
a column. A record with an unknown `kind` and no children draws
nothing.

| Kind | Keys | |
|---|---|---|
| `column` | `children`, `gap` | Its children, one under another. |
| `row` | `children`, `gap` | Its children, side by side. |
| `grid` | `children`, `cols`, `gap` | Its children in columns, each row as tall as its tallest child. `cols` is a count, or a list of weights. With `grow` it takes the height it is offered and shares the extra evenly among its rows; each child is then offered its row's height (which a `fill` button takes). |
| `section` | `children`, `gap` | A column on a bordered panel. |
| `scroll` | `id`, `h`, `lines`, `child` | One child in a scrolling area `h` pixels tall (240 if left out), or `lines` lines of body text tall at the text scale in force. With `grow` it is at least that, and takes its share of a column's spare height. |
| `split` | `left`, `right`, `left_w` | Two panes with a divider. `left_w` is the left pane's width (220 if left out). |
| `label` | `text`, `muted`, `role`, `wrap`, `shrink`, `trunc` | A line of text. `role: "title"` is the heading style, `role: "display"` the large figures of a readout. `wrap: true` breaks it over lines. `shrink: true` draws text too wide for one line in its role in the next smaller one that holds it (display, title, then body text, wrapped if `wrap`), and keeps the height of one line of the role it was given, its text on the bottom of it, so a readout does not move what is below it. `trunc: true` is a line meant to be cut with "…" when it is longer than its place (a page's title, a link's address): it is not said as squeezed. |
| `icon` | `name`, `size` | A named icon. `size` is from 12 to 64. |
| `button` | `id`, `label`, `icon`, `icon_only`, `variant`, `disabled`, `fill` | Fires `{ id, fields }`. With `icon_only: true` it is a square key with its glyph in the middle, and `label` is still its name. `variant` is `"primary"` (the accent fill), `"danger"`, `"quiet"` (flat, a step below a raised button: secondary keys) or `"accent"` (raised, its label in the accent colour: a keypad's operators). `fill: true` makes it as wide as its place (a grid cell, a row's `flex` share, a column's width) and as tall as any height it is offered beyond its own. |
| `toggle`, `checkbox` | `id`, `label`, `on`, `disabled` | A switch or a box. Fires `{ id, fields }`; the script flips `on` in its state. |
| `field` | `id`, `label`, `value`, `secret`, `submit`, `cancel`, `focus`, `autofocus`, `follow`, `live`, `caret`, `select`, `disabled`, `rest`, `focus_select`, `rev`, `complete`, `drives`, `leave` | A line of text to edit, of up to 2048 bytes. `value` is its first content; with `follow: true` it is its content whenever it changes, except while the person is typing there (the field has the focus and its text is not what the view last gave or what the script last saw in an event's `fields`): then the field waits, and takes it when the focus goes or the typing is handed over (an address field following the page's URL). `autofocus: true` gives it the focus when it first appears (a new `id` is a new field), once, as a new tab's address field takes the keyboard. `secret: true` shows dots, and its text is wiped from memory when a view leaves the field out and when the window ends. `disabled: true` shows the field muted with its text kept, and the focus passes it by. `submit` names a button that Enter presses, and `cancel` an id that Escape fires. `focus: true` holds the keyboard (above). `live: true` fires `{ id, fields, carets }` with the field's own id at every edit that changes its text. `caret: N` puts the caret after the Nth character of the first content, and `select: true` selects all of it, so typing replaces it; either only when the field first appears (a new `id` is a new field). A field is always as wide as its place; `align: "end"` keeps its text at the right end while it fits. `rest: true` shows the field from its start whenever it does not have the focus, whatever its caret's place, cut with "…" (an address shows its scheme and host, not its tail); `rest: { text, strong: [from, to] }` shows that text there instead while the field holds what the view gave it, the bytes `from` to `to` in the text's ink and the rest muted. `focus_select: true` selects all of the text when a click or Tab gives the field the focus. A change of `rev` (a number) makes `value` the text again even under the person's hands. `complete: TEXT`: while the person types at the field's end and TEXT starts with what is there (in either case), the rest of TEXT follows the caret, selected, so the next letter replaces it, Enter takes it and Backspace drops it (and none is offered again until something is typed). `drives: LIST`: Up and Down in the field, and Tab and Shift Tab while that list has rows, step the list's selection and fire its event (not activated), the keyboard staying in the field; Up from its first row (or from a list shown `active: false`) leaves it with none, `row` empty. `leave: ID` fires when the focus goes from the field to another widget and nothing else fired. |
| `list` | `id`, `key`, `rows`, `cols`, `h`, `lines`, `auto`, `selected`, `sort`, `tail`, `fit`, `empty`, `active`, `pick` | A scrolling table. Each row is `{ id, cells }`, with an optional `icon`. Each of `cols` is `{ title, w, right }`. Fires `{ id, row, activated, col }`. `lines: N` in place of `h` makes it N rows tall (and its header) at the text scale in force. `pick: true`: one click on a row opens it (`activated`), for a list of choices. |
| `tabs` | `id`, `items`, `selected`, `bar`, `close` | A strip of up to 8 tabs, each a string. A click fires `{ id, row, activated, col }` with the tab's label in `row` and its index in `col`. With `close: ID` each tab carries a close glyph, and a click on it fires the same record with ID as its `id`. With `bar: true` as the first child of the root, the strip runs edge to edge under the title row; in the `header` it sits in the title row itself. |
| `chart` | `title`, `caption`, `values`, `h` | A history graph. `values` is a list of numbers from 0 to 1000, the newest last. |
| `meter` | `label`, `value`, or `labels`, `values` | One bar, or a bar for each of `values`, each from 0 to 1000. |
| `breadcrumbs` | `id`, `path`, `root`, `can_lock`, `can_leave` | A path as a row of parts. A click on a part fires a list event with that part's path in `row`. |
| `image` | `h`, `zoom`, `pan_x`, `pan_y` | The picture this program was handed (see [`picture-info`](picture-info.md)), in the room offered or `h` pixels tall (300 if left out). `zoom` is a percentage of its own size, or 0 for the whole picture, never enlarged. `pan_x` and `pan_y`, 0 to 1000, say where the view is over a picture larger than its place. With no picture it draws nothing. |
| `page` | `id`, `url`, `nav`, `step`, `step_nav`, `visible`, `h`, `scripts`, `zoom`, `find`, `find_nav`, `node`, `exit` | A web page in its own domain. It loads `url` the first time and whenever `nav` changes, never because `url` did: a `url` the page reported, taken back into the leaf, is where it already is. A change of `step_nav` steps the page `step` entries (-1 back, 1 forward) through its own document's history: `popstate`, no load. Fires `{ id, kind, text, code }`; a `url` event's `code` says how it came, in its low byte (0 a document loaded, 1 an entry pushed, 2 the entry rewritten, 3 a step through the entries), and the page's place in its document's entries above (`code / 256`). |

Any child may also carry `flex` (its share of a row's width), `optional`
(in a `header`, left out when the header is too narrow), `min` (in a
`header`, the least a flexible child takes, in button heights), `grow`
(its share of a column's spare height) and `align` (`"center"`,
`"end"` or `"top"`). `align` places a child narrower than its place;
a wrapped label also aligns each of its lines that way.

A window is as tall as its content until it is made larger (maximized,
or on a tall screen). What happens to the extra height is `grow`'s to
say. A list, a chart, a page, an image or a `scroll` area with `grow`
takes it, and a `grid` with `grow` shares it among its rows. A column
or a section with `grow` takes it too, and keeps what it holds at its
top, so a growing column that holds nothing
(`{ kind: "column", grow: true, children: [] }`) is a gap that pushes
whatever follows it to the bottom of the window. A `split` passes its
height to both panes. With no `grow` anywhere, a larger window has its
content at the top and nothing below it.

The window keeps an inset of its own ground around its content. A
child of the root column with `bleed: true` does not: it runs the
window's whole width, directly under the title row (or the tab bar)
when it is first, to the bottom edge when it is last, and with no gap
above or below it. `bleed: N` is the same with an inset of N pixels
of its own on every side (a status line's few). The other children
keep the window's inset: a run of them between bleeding ones is inset
on every side, as a whole window's content is, with the root's `gap`
between them. The browser's page bleeds, and so does its status line
(`bleed: 4`); its find bar, panels and downloads keep the inset. The
word means nothing below the root column, and a window without it is
laid out as it always was.

The root of the tree may carry three more keys. `dialog` is a record
`{ id, title, cancel, w, children }` drawn as a sheet over the
window; while it is there only its widgets take input, and Escape
fires the id in `cancel`. `menus` is a record like the spec's, and
replaces the spec's menus for that render. `header` is a widget, or a
`row` of them, drawn in the window's title row beside the close,
minimize and maximize buttons, where the title would be; the window
then spends no row of its own on them.

## The header

A header holds what says where the window is: its tabs, a path of
`breadcrumbs`, a search `field`, a few buttons, a label. The title is
not drawn when there is a header. It is still the window's name: the
top bar and the dock show it, and `restore-window` finds the window
by it.

The header is one line, laid out in the room right of the window's
buttons. However full it is, a stretch three buttons' heights wide is
left to the window, to be dragged by:

1. A child with no `flex` is as wide as its content. A child with
   `flex`, and every `tabs`, `breadcrumbs` and `field`, shares what is
   left, and is never narrower than twice a button's height (`min: N`
   says N times: an address field asks for more). Tabs that
   do not fit scroll, with arrows at their ends. A path that does not
   fit shows "…" for its first folders, and the folder you are in
   always. A field scrolls its text. The stretch left to the window
   comes right after the last of these (at the end of the row when
   there is none), so the children after a path or a field stay at the
   window's right edge.
2. When that does not fit, the children marked `optional: true` are
   left out one at a time, the first listed first, until it does. A
   label that repeats the window's name beside its tabs is the usual
   one to mark.
3. When it still does not fit (larger text, a narrower window), the
   header is not in the title row: the title comes back, and the
   header is a row of its own under it, in the title row's colour,
   laid out by the same rules across the window's width. What does not
   fit even there is cut at the window's right edge, and a button or a
   label cut this way is said in the log as `gui: squeezed`, which the
   drills fail on.

A header that is one `tabs` with `bar: true` is in the title row only
while every tab fits there whole. When they do not, the title comes
back and the tabs are the bar under it, edge to edge, as a `bar: true`
strip at the top of the body is: a strip that scrolls in the title row
is worse than a row of its own.

The log says where the header is whenever that changes: `gui: header
KIND NAME in the title row` or `under the title row`, with `(want N
px, room M)`, where KIND is the header's `kind`, NAME its `id` (or
label), `want` what it needs at the least and `room` what the title
row has for it once the window's stretch is left out.

A header can hold any widget that is one line tall: `button`s (with
`icon_only: true` a glyph, its `label` still its name), `tabs`,
`breadcrumbs`, a `field` (an address or a search: it takes the keyboard
as anywhere, and Enter presses its `submit`), `label` and `icon`. The
browser's title row is the example: Back, Forward and Reload, its
address field (`min: 8`, `follow: true`), its actions, the tabs as
the bar under the title row (a header and a bar can both be there,
and when the header goes under the title row the bar goes under it).

The parts of the header no widget takes move the window when dragged
and maximize it on a double click, as the title does. Its widgets take
their own clicks and keys, and they come first when Tab moves the
focus. Behind a `dialog` the header takes no input. While the window
is not in front, its header is drawn muted, as the title was: its text
in the secondary colour and the selected tab's underline in the
outline colour (the selected tab keeps its raised shape).

A window with `trusted: true` has no header: a view that gives it one
stops `gui` with an error.

A list event has `row`, the id of the selected row, and `activated`,
true when the row was opened by Enter or a second click. A click on a
column's header has an empty `row` and the column's index in `col`;
otherwise `col` is -1.

## Arguments

| Argument | |
|---|---|
| `spec` | The record described above. |
| input | The spec, when it is piped in and not given as an argument. |

## Answers

The last state, whatever `update` made of it: the state with `done`
set, or the state as it stood when the window was closed.

Everything that goes wrong stops the line with an error and not an
`err` value. `gui: a record { init, update, view } expected` when
there is no spec. ``gui: `view` (a fn) is required``, the same for
`update`, and ``gui: `view` and `update` must be functions``. `gui:
the trusted path was refused (no token, or the wrong one)`. `gui: a
trusted window has no header` for a trusted window whose view has a
`header`. `gui:
cannot open a surface` and `gui: commit failed` when the compositor
refuses. `gui: a widget limit was hit; the log names it`. `gui: the
display channel closed` when the compositor goes away. `gui: the
remote app did not answer` for a `node` that took the app and then
said nothing. An error inside `view` or `update` ends the window
too, unless `isolate` caught it.

## Examples

```msh
let final = (gui {
    title: "Counter"
    init:  { count: 0 }
    view: (fn [state] {
        { kind: "column", children: [
            { kind: "label", text: ("Count: " + (str $state.count)) }
            { kind: "button", id: "inc", label: "Increment", variant: "primary" }
            { kind: "button", id: "quit", label: "Close" }
          ] }
      })
    update: (fn [state, ev] { match $ev.id {
        "inc" => { $state | merge { count: ($state.count + 1) } }
        "quit" => { $state | merge { done: true } }
        _ => $state
      } })
  })
echo $final.count
```

```msh
gui {
    title: "moss login"
    init:  { msg: "enter your credentials" }
    view: (fn [state] {
        { kind: "column", children: [
            { kind: "label", text: $state.msg }
            { kind: "field", id: "user", label: "user" }
            { kind: "field", id: "pass", label: "pass", secret: true, submit: "login" }
            { kind: "button", id: "login", label: "log in", variant: "primary" }
          ] }
      })
    update: (fn [state, ev] { match $ev.id {
        "login" => { { msg: ("hello, " + $ev.fields.user), done: true } }
        _ => $state
      } })
  }
```

## Needs

A display (`display` in a unit's `give`): without one the command
does not exist. That is a script run by `mshrun` in a unit given the
compositor, or a session's display. The serial system shell has
none. The font service (`font`) gives the window its type.

Some keys need more. `trusted` needs the login token given to the
greeter's unit. `isolate` needs a spawner. `node` needs the fabric.
A `page` widget needs a spawner and a network view.

## See also

- [`log`](log.md) to say something from inside `update` while the window is open.
- [`restore-window`](restore-window.md), [`toggle-window`](toggle-window.md) and [`quit-window`](quit-window.md) to reach a window by its title.
- [`display-modes`](display-modes.md), whose answer is rows for a `list`.
- [`page-info`](page-info.md) for the domain behind a `page` widget.
- [The desktop](../desktop.md) and [The web](../web.md).
