# web-render

Load a web page, run its scripts, and answer its document.

```sig
web-render [url: string, options?: record]
    -> ok { url: string, title: string, dom: record, eval: string } | err string
```

`web-render` loads a page the way a window would, but shows nothing.
It starts a page domain for the one call, has it fetch and lay out
the page and run its scripts, and then takes the document back as
the tree `html-parse` makes. The domain is destroyed when the call
ends. The page reaches the network through this program and so can
reach only what this program's network view allows.

The command waits. After the page has loaded it keeps the page's
timers running until none is pending, for up to 2 seconds, so a page
that builds itself after loading has time to finish. `settle` changes
that limit.

## Arguments

| Argument | |
|---|---|
| `url` | The address of the page. |
| `options` | Optional. A record of any of the three keys below. |

| Option | |
|---|---|
| `settle` | Milliseconds to keep the page's timers running after it loads. 2000 if left out; at most 120000. |
| `select` | A CSS selector. Only the matching elements come back, which keeps a large page within the script's memory. |
| `eval` | JavaScript for the page to evaluate once it has settled. Its value comes back as text. |

## Answers

`ok` with a record:

- `url`: the page's address at the end, after any redirect or
  navigation by its scripts.
- `title`: the page's title.
- `dom`: the document, as `html-parse` gives it. With `select`, a
  record with the `tag` `#fragment` whose `children` are the matches.
- `eval`: the text of what `eval` came to. Empty when it was not
  asked for.

`err` with a message that begins `web-render:` and says why:

- `this program holds no spawner`, `no network view`, `out of
  channels`: the program cannot host a page.
- `no room to stage the page image`, `the webpage image is not in the
  store`, `the page domain could not be spawned`: the page domain
  could not be started.
- `the load failed (WHY)`: the page could not be fetched. `WHY` is
  one of `bad_url`, `scheme`, `resolve`, `connect`, `protocol`,
  `too_large`, `redirects`, `busy`, `policy`, `memory`, `quota`, or
  `the server refused`.
- `the page died`: the page's domain ended, by a fault or by running
  out of memory.
- `the page never finished`, `the page never answered`, `the page
  took no command`: the page stopped responding.

An option of the wrong type stops the line: `web-render: settle must
be milliseconds`, `select must be a selector`, `eval must be a
script`.

## Examples

```msh
let rendered = (web-render http://www.moss.test:8080/)?
($rendered.dom | html-select "h1")? | map { $it | html-text }
let opts = { settle: 30000, select: "#result", eval: "typeof log === 'string' ? log : ''" }
match (web-render http://www.moss.test:8080/acid3/test.html $opts) { ok $r => $r.eval; err $e => $e }
```

## Needs

A spawner (`spawner` in a unit's `grant`), a network view (`net` in
its `give`), and a view of the program store that holds the `webpage`
image. It exists in scripts run by `mshrun`; one whose unit lacks any
of these gets the matching `err`. The serial system shell does not
have the command.

## See also

- [`fetch`](fetch.md) for a page's markup without running it.
- [`html-select`](html-select.md) and [`html-text`](html-text.md) to read the `dom`.
- [`js-run`](js-run.md) to run a script with no page.
- [`page-info`](page-info.md) for a page shown in a window.
- [The web](../web.md).
