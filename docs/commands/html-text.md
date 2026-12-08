# html-text

Take the readable text out of HTML.

```sig
html-text [html?: string | record | list] (input?: string | record | list)
    -> string
```

`html-text` answers what a page says, without its markup. Text is
taken in document order. Block elements start and end lines, `br`
breaks one, list items are marked, and table cells are separated by
a tab. Runs of white space become one space, except inside `pre` and
`textarea`, which are kept as written. `script`, `style`, `template`,
`noscript` and `head` say nothing. The result is trimmed.

The page may be markup, a tree from `html-parse`, or a list of such
trees, so it also gives the text of one element from `html-select`.

## Arguments

| Argument | |
|---|---|
| `html` | Optional. Markup as a string, a parsed tree, or a list of trees. Left out, the input is used. |
| input | The markup or tree, when `html` is left out. |

## Answers

The text, a `string`.

With no markup from either place the line stops with `html-text:
give it markup or a parsed tree, as an argument or through the
pipe`.

## Examples

```msh
let words = ($r.body | html-text)
html-text "<h1>Hi   there</h1><p>one <b>two</b></p>"
($doc | html-select "h1")? | map { $it | html-text }
($doc | html-select "#list li")? | map { $it | html-text } | join "\n"
```

## Needs

Nothing. Every shell and script has it. The parsing runs inside the
program that calls it, within that program's own memory, and nothing
in the markup is run.

## See also

- [`html-parse`](html-parse.md) for the page as a tree.
- [`html-select`](html-select.md) to pick the part to read.
- [The web](../web.md).
