# screen

Describe the firmware's frame buffer.

```sig
screen
    -> ok { width: int, height: int, row_bytes: int, pixel_bits: int, said_bits: int, address: string, bytes: int } | err (no_firmware | no_screen)
```

`screen` asks the board's firmware driver what frame buffer the
firmware set up: its size, how its rows are laid out, and where it
is.

## Arguments

None.

## Answers

`ok` with a record:

- `width`, `height`: the size in pixels.
- `row_bytes`: the bytes in one row.
- `pixel_bits`: the bits in one pixel, worked out from `row_bytes` and
  `width`. This is what the firmware really gives.
- `said_bits`: the bits in one pixel as the firmware says. It can
  differ from `pixel_bits`.
- `address`: the low 32 bits of where the buffer is, as eight hex
  digits.
- `bytes`: the size of the buffer.

`err no_firmware` when the program holds no firmware driver, or the
driver did not answer. `err no_screen` when the firmware has no frame
buffer to describe.

## Examples

```msh
(screen)?
match (screen) { ok $s => ($s.pixel_bits == $s.said_bits); err _ => false }
(screen)? | get width
```

## Needs

The channel of the board's firmware driver (`firmware` in a unit's
`give`). The serial system shell is given it where the board has such
a driver. A script run by `mshrun` is not wired to it and always gets
`err no_firmware`.

## See also

- [`cpu`](cpu.md), the other question for the firmware.
- [`display-info`](display-info.md) for the display a session draws on.
