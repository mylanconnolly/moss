# css-parse

Parse a stylesheet into a list of rules.

```sig
css-parse [css?: string | record | list] (input?: string | record | list)
    -> list
```

`css-parse` reads CSS and answers its rules as data. Given a string,
it parses the string as a stylesheet. Given a tree from `html-parse`,
or a list of such trees, it parses the text of every `style` element
in it, in order.

Markup as a string is not looked into for `style` elements: parse it
with `html-parse` first.

## Arguments

| Argument | |
|---|---|
| `css` | Optional. A stylesheet's text, or a parsed page. Left out, the input is used. |
| input | The stylesheet or parsed page, when `css` is left out. |

## Answers

A list of records, one a rule, in the order written. A rule the
parser could not read is left out.

- A style rule is `{ selector, declarations }`. `selector` is its
  text. `declarations` is a record from each property's name to its
  value as text, with ` !important` on the end where it was written.
- `@media` and `@supports` are `{ at, prelude, rules }`: the name
  without the `@`, the text before the block, and the rules inside as
  a list of the same kind.
- Any other at-rule with a block is `{ at, prelude, block }`, the
  block as text.
- An at-rule with no block is `{ at, prelude }`.

With no markup from either place the line stops with `css-parse:
give it markup or a parsed tree, as an argument or through the
pipe`.

## Examples

```msh
let sheet = ($doc | css-parse)
css-parse "h1 { color: red; margin: 0 !important }"
$sheet | first 1 | map { $it.selector }
(cat site.css)? | css-parse | len
```

## Needs

Nothing. Every shell and script has it. The parsing runs inside the
program that calls it, within that program's own memory, and nothing
in the markup is run.

## See also

- [`html-style`](html-style.md) for what the rules come to on an element.
- [`html-parse`](html-parse.md) for the page to take the styles from.
- [The web](../web.md).
