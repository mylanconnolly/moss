# copy-text

Put text on the clipboard.

```sig
copy-text [text: string]
    -> bool
```

`copy-text` puts text where a paste in any window finds it, as
copying a selection with the keyboard does.

## Arguments

| Argument | |
|---|---|
| `text` | What to copy. |

## Answers

`true` when it was copied; `false` when this program was handed no
clipboard.

## Examples

```msh
copy-text $answer.text
```

## Needs

The clipboard, given by a unit file as `{ tag: clip, unit: clipsvc }`.
