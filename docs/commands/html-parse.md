# html-parse

Parse HTML into a tree of records.

```sig
html-parse [html?: string] (input?: string)
    -> record
```

`html-parse` reads a page's markup and answers the document as data:
records and lists, like any other value. Markup that is not well
formed is still parsed, the way a browser would read it.

## Arguments

| Argument | |
|---|---|
| `html` | Optional. The markup. Left out, the input is used. |
| input | The markup, when `html` is left out. |

## Answers

A record for the document: `{ tag, attrs, children }` with the `tag`
`#document`. Under it, each node is a record of one of four shapes:

- An element is `{ tag, attrs, children }`: its name, a record of its
  attributes (each a string), and a list of the nodes inside it.
- Text is `{ text }`.
- A comment is `{ comment }`.
- A doctype is `{ doctype }`, holding its name.

An attribute with a namespace prefix has the key `prefix:name`. A
`template` element's contents are given as its children.

With no markup from either place the line stops with `html-parse:
give it markup or a parsed tree, as an argument or through the
pipe`.

## Examples

```msh
let doc = ($r.body | html-parse)
html-parse "<p class=note>Hello <b>there</b></p>"
(cat page.html)? | html-parse | get children | len
$doc | html-select "a[href]"
```

## Needs

Nothing. Every shell and script has it. The parsing runs inside the
program that calls it, within that program's own memory, and nothing
in the markup is run.

## See also

- [`html-select`](html-select.md) to find elements in the tree.
- [`html-text`](html-text.md) for what the page says.
- [`fetch`](fetch.md) to get a page's markup.
- [`web-render`](web-render.md) for the document after a page's scripts have run.
- [The web](../web.md).
