# js-run

Run a JavaScript program and answer what it made.

```sig
js-run [source: string, options?: record]
    -> ok { value: string, lines: list } | err string
```

`js-run` runs a JavaScript program in a domain of its own. The
domain is started for the one run and destroyed after it. It holds
nothing but a channel back to this program: no files and no network,
unless the options lend them.

The command waits until the program ends.

## Arguments

| Argument | |
|---|---|
| `source` | The program's text. |
| `options` | Optional. A record of any of the three keys below. |

| Option | |
|---|---|
| `module` | `true` runs the source as a module, with `import` and top-level `await`. |
| `fs` | A path to a folder in this program's view. The program is lent that folder and nothing else: its `moss:fs` module and its relative imports read and write there. |
| `net` | `true` lends this program's network view, through the same broker a web page's fetches go through, as the `moss:net` module. |

## Answers

`ok` with a record:

- `value`: the text of the value the program ended with. A module's
  is empty.
- `lines`: a list of the lines the program printed, in order.

`err` with a message that begins `js-run:` and says why:

- `uncaught ...`: the program threw and nothing caught it, or it was
  not valid JavaScript. The exception's text follows: a syntax error
  names `SyntaxError`.
- `the script died`: the domain ended, as when it runs out of memory.
- `this program holds no spawner`, `out of channels`, `no room to
  stage the script image`, `the jsrun image is not in the store`, `the
  script domain could not be spawned`: the domain could not be
  started.
- `this program holds no filesystem view to lend`, `no view at PATH`:
  the `fs` option could not be honoured.
- `this program holds no network view to lend`: the `net` option
  could not be honoured.
- `the source is larger than the data buffer`: the program's text is
  too long to hand over. The host has a few more short reasons of
  this kind for a channel or a buffer it could not set up.

Two mistakes stop the line and are not results: `js-run: the source
is needed`, and `js-run: fs must be a path`.

## Examples

```msh
let r = (js-run "[1, 2, 3].map(x => x * x).reduce((a, b) => a + b)")?
echo $r.value
match (js-run "throw new TypeError('boom')") { ok $v => $v.value; err $e => $e }
let m = (js-run $mod { fs: state/jsdrill, module: true })?
$m.lines | join "\n"
```

## Needs

A spawner (`spawner` in a unit's `grant`) and a view of the program
store that holds the `jsrun` image. `fs` needs a filesystem view to
lend from, and `net` a network view. It exists in scripts run by
`mshrun`; one whose unit lacks a spawner gets `err`. The serial
system shell does not have the command.

## See also

- [`web-render`](web-render.md) to run a page's scripts with its document.
- [`spawn`](spawn.md) to run msh in a domain of its own.
- [JavaScript](../javascript.md).
