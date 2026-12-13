# download-start

Start a download beside the window: the Save dialog, then the bytes.

```sig
download-start [url: string]
    -> ok string | err string
```

`download-start` hands an address to this window's broker, the one
that fetches for its `page` widgets, and answers at once with the
download's id. The rest happens beside the window while it goes on
working: the session's Save dialog asks the user where the file goes,
and once they have named it the broker fetches the address and the
document broker writes it there a part at a time.

Nothing is written under the chosen name until the last part is in:
the parts go to a staging file beside it, which is renamed over the
name at the end. A download that is cancelled, fails, or whose window
closes leaves no file under the name, and its staging file is removed.

The window hears how a download goes as events for its `update`,
`{ id, kind: "transfer", state, got, total, name, text, in_front }`:

- `state`: `asking` while the Save dialog is up, `fetching` while the
  bytes come, then `saved`, `failed` or `cancelled`.
- `got`: the bytes received so far. `total`: the size the site gave,
  or -1 when it gave none.
- `name`: the file's name, as suggested from the address until the
  user names it.
- `text`: once it has ended, a sentence saying how ("Saved as
  notes.txt.", "Not saved: the site answered 404.").
- `in_front`: whether the window had the keyboard and was not
  minimized when the event was handed over: an app that tells the
  person of an ending they did not see (`notice-send`) decides by it.

Progress comes at most twice a second; each change of state comes at
once and is never dropped.

The address is fetched as the window's pages fetch: `http` and `https`
only, ten redirects at most, and a site that sends nothing for ten
seconds has failed. It may be as large as 4 GB, a download's own limit
(not a page's 24 MB: nothing holds it whole); a site that says it is
larger is refused before anything is written, and a body that grows
past it is stopped. The file is saved as the bytes the site sent,
whatever they are. A volume that fills ends it `failed` ("there is no
room left for it where it was being saved") with nothing kept.

The Save dialog suggests a name from the address's last part, its
%-escapes read and made safe: no `/`, `\` or `:`, no leading dot, no
control characters, at most 56 bytes, "download" when nothing is left.
The name the user types is the one used.

At most three downloads run at once. Closing the window cancels the
ones still running; closing a tab does not.

## Arguments

| Argument | |
|---|---|
| `url` | The address to download, as a page reported it. |

## Answers

`ok` with the download's id, such as `d3`: the id of its `transfer`
events and what [`download-cancel`](download-cancel.md) takes.

`err` with a sentence when it does not start: `Three downloads are
running; wait for one, or cancel one.`, `This
program has no Save dialog, so it cannot save a download.`, `The
browser's broker is not running yet; load a page first.` (no `page`
widget has been shown), or `That address is too long to download.`

An argument that is not a string stops the line with
`download-start: an address is needed`.

## Examples

```msh
match (download-start $offer.url) {
  ok $id => ($state | merge { running: ($state.running + [$id]) })
  err $why => ($state | merge { note: $why })
}
match $ev.kind { "transfer" => (match $ev.state { "saved" => (log ("saved " + $ev.name)); _ => "" }); _ => "" }
download-start "http://www.moss.test:8080/notes.txt"
```

## Needs

A display (`display` in a unit's `give`), a file picker (`picker`),
and a window that has shown a `page` widget, whose broker does the
fetching (so a spawner and a network view, as `page` needs). The
download reaches the user's files only through the file the user
chose in the Save dialog.

## See also

- [`download-cancel`](download-cancel.md) stops one.
- [`gui`](gui.md) for the `page` widget and the events.
- [`save-as`](save-as.md) saves data the script already holds.
- [The web](../web.md).
