# html-style

Compute the CSS style of the elements a selector matches.

```sig
html-style [selector: string, html?: string | record | list] (input?: string | record | list)
    -> ok list | err string
```

`html-style` works out what each matched element would look like:
it applies the built-in browser stylesheet and the page's own
`style` elements and `style` attributes, and answers the computed
values. The page is styled as for a window 1280 by 1024 pixels. No
script runs and nothing is drawn.

## Arguments

| Argument | |
|---|---|
| `selector` | A CSS selector naming the elements to report. |
| `html` | Optional. Markup as a string, a parsed tree, or a list of trees. Left out, the input is used. |
| input | The markup or tree, when `html` is left out. |

## Answers

`ok` with a list, one record for each matched element in document
order. The keys are CSS's own names:

- `display`, `position`, `float`, `font-style`, `text-align`,
  `text-decoration`, `white-space`, `list-style-type`, `visibility`:
  the keyword, a string.
- `color`, `background-color`: the colour as CSS text.
- `font-size`: pixels, a `float`. `font-weight`: an `int`.
- `font-family`: a list of family names.
- `line-height`: the string `normal`, or a `float`.
- `width`, `height`: pixels as a `float`, or a string: a percentage
  such as `50%`, a `calc(...)`, or `auto`.
- `margin`, `padding`: a list of four such values, one a side.
- `border-width`: a list of four `float`s, in pixels.
- `opacity`: a `float`.

`err "not a selector: SELECTOR"` when the selector cannot be parsed.

With no markup from either place the line stops with `html-style:
give it markup or a parsed tree, as an argument or through the
pipe`.

## Examples

```msh
let h1 = (($doc | html-style "h1")? | first 1)
let note = (($doc | html-style "p.note")? | map { $it.font-style })
(html-style "p" "<style>p { color: red }</style><p>x</p>")? | get color
```

## Needs

Nothing. Every shell and script has it. The parsing runs inside the
program that calls it, within that program's own memory, and nothing
in the markup is run.

## See also

- [`html-select`](html-select.md) for the elements themselves.
- [`css-parse`](css-parse.md) for a stylesheet's rules as written.
- [`web-render`](web-render.md) for a page styled after its scripts have run.
- [The web](../web.md).
