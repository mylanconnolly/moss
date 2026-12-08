# html-select

Find the elements a CSS selector matches.

```sig
html-select [selector: string, html?: string | record | list] (input?: string | record | list)
    -> ok list | err string
```

`html-select` runs a CSS selector over a page and answers the
elements it matches, in document order, each as the record
`html-parse` makes. The page may be markup, a tree from `html-parse`,
or a list of such trees.

## Arguments

| Argument | |
|---|---|
| `selector` | A CSS selector, such as `head > title` or `a[href]`. |
| `html` | Optional. Markup as a string, a parsed tree, or a list of trees. Left out, the input is used. |
| input | The markup or tree, when `html` is left out. |

## Answers

`ok` with a list of element records, `{ tag, attrs, children }`. No
match is an empty list, not an error.

`err "not a selector: SELECTOR"` when the selector cannot be parsed.

With no markup from either place the line stops with `html-select:
give it markup or a parsed tree, as an argument or through the
pipe`. A tree that is not records and lists
of the shapes `html-parse` makes also stops the line.

## Examples

```msh
let titles = (($doc | html-select "head > title")? | map { $it | html-text })
let links = (($doc | html-select "a[href]")? | map { $it.attrs.href })
(html-select "#list li" $doc)? | len
match ($doc | html-select "p[") { ok _ => "matched"; err $e => $e }
```

## Needs

Nothing. Every shell and script has it. The parsing runs inside the
program that calls it, within that program's own memory, and nothing
in the markup is run.

## See also

- [`html-parse`](html-parse.md) for the shape of the records.
- [`html-text`](html-text.md) to read what a match says.
- [`html-style`](html-style.md) for the computed style of the matches.
- [The web](../web.md).
