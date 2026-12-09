# picture-info

Tell what picture this program was last handed.

```sig
picture-info
    -> record
```

`picture-info` is for the Pictures application's own script. A
picture reaches the viewer from Files; the runtime reads and decodes
it, and an `image` widget draws it. The script never holds the file's
bytes or its pixels. This command says what the picture is, or why
it could not be shown.

When a picture arrives, the window's `update` is called with
`{ id: "picture", kind: "picture", text: NAME, code }`, `code` 1
when it can be shown and 0 when it cannot.

## Answers

A record:

| Field | |
|---|---|
| `present` | `true` once a picture has been handed over, whether or not it could be shown. |
| `ok` | `true` when it was decoded and can be drawn. |
| `name` | The file's name, without its folder. |
| `width`, `height` | Its size in pixels. 0 when it was not decoded. |
| `bytes` | The file's size. |
| `format` | `PNG`, `JPEG` or `GIF`; empty when it is none of them. |
| `why` | When `ok` is false, a sentence saying why, written to be shown to the person. |

Before any picture has come, `present` is false and the rest are
empty or 0.

## Examples

```msh
(picture-info).name
let p = (picture-info); if $p.ok { (str $p.width) + " by " + (str $p.height) } else { $p.why }
```

## Needs

A program built to hold pictures and given the picture broker's
receiver. Of the system's programs that is Pictures. Anywhere else
`present` is always false.

## See also

- [`view-file`](view-file.md), which hands a picture over.
- [`gui`](gui.md) for the `image` widget.
