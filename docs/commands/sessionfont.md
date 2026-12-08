# sessionfont

Set or clear the session's font and appearance layer.

```sig
sessionfont [layer?: string] (input?: string)
    -> any
```

`sessionfont` pushes a user's font layer, the text of a `font.msh`
settings file, to the font service. The service merges it over the
system's settings, and every program that draws text through it
follows: the change is for the whole session, not this program.

With no text, or an empty one, the user's layer is cleared and the
system's settings apply again. The top bar does this as the session
ends.

After the push, a program that holds the display's control endpoint
also tells the compositor the appearance changed, so the top bar and
the dock take their new sizes at once.

## Arguments

| Argument | |
|---|---|
| `layer` | Optional. The text of the layer. Left out, the input is used; with neither, the layer is cleared. |
| input | The text of the layer, when `layer` is left out. |

## Answers

Nothing, whether or not the push arrived. A program with no font
service does nothing and says nothing. Use `appearance` to see what
took effect.

## Examples

```msh
match (cat "conf/font.msh") { ok $l => { sessionfont $l }; _ => null }
sessionfont (cat "conf/font.msh")?
(cat "conf/font.msh")? | sessionfont
sessionfont
```

## Needs

A display (`display` in a unit's `give`), without which the command
does not exist, and the font service (`font`). The session's top bar
and Settings app use it. The serial system shell does not have it.

## See also

- [`appearance`](appearance.md) for what is in effect after the push.
- [`sessionlocale`](sessionlocale.md), the same idea for language and region.
- [The desktop](../desktop.md).
