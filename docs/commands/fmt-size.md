# fmt-size

Write a number of bytes the way a person reads a size.

```sig
fmt-size [bytes?: int] (input?: int)
    -> string
```

`fmt-size` answers a size in the largest unit that leaves it at 1 or
more, to three figures at most: one decimal place below 100, none
from 100 up, and no `.0`. It is rounded to the nearest.

| Bytes | |
|---|---|
| `512` | `512 B` |
| `1536` | `1.5 KB` |
| `53958320` | `51.5 MB` |
| `107374182400` | `100 GB` |
| `2000000000000` | `1.8 TB` |

A KB is 1024 bytes, as everywhere in the system: `8mb` in a unit
file, a budget, `df`.

Every part of the system that shows a size writes it this way
(Files, Software Update, Activity, a download's progress, `ls`, the
log), from one piece of code. A script that shows one should use this and not
divide by 1024 itself.

## Arguments

| Argument | |
|---|---|
| `bytes` | A whole number of bytes. It can come down the pipe instead. A negative number is written as `0 B`. |

## Answers

A string.

The line stops when there is no number, or what is given is not a
whole number.

## Examples

```msh
fmt-size (df).free
(stat "notes.txt")?.size | fmt-size
"The update is " + (fmt-size $need) + "."
```

## Needs

Nothing.

## See also

- [`df`](df.md), whose `free` and `total` are bytes.
- [`fmt-number`](fmt-number.md) for other numbers, in a locale's way.
