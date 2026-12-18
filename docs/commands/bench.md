# bench

Measure this machine and print one line a result.

```sig
bench [...: string]
    -> ok any | err (not_found | unreadable | bad_digest | bad_manifest | no_such_path | refused)
```

`bench` times what the machine is made of: the processor's clock, its
caches and memory, its translation buffer, a page fault, a system call,
and the loops a picture is painted with. Each result is one short line
that names what was measured, so a table from this machine lines up
with one from another:

```
bench: start 2026.12.18.1200-c7469ba on rpi5, 4 cores, 8064 MB, 2398 MHz
bench: machine memcpy-8M 5123 MB/s
bench: pixels blend-8M-own 1.95 ns/px
bench: done 25 results in 3.1 s, 2401 MHz
```

The lines go to this console and to the system log, so on a machine
with a serial console they reach it too. The whole run is kept in the
file `state/bench/VERSION-TIME.txt`, which can be read later in Files.

`bench` with no words runs the `machine` and `pixels` groups. Name
groups to run only those; `bench list` names them all.

## Arguments

| Argument | |
|---|---|
| `...` | Groups to run, or `list`. |

| Group | What it measures |
|---|---|
| `machine` | The clock (from a chain of additions, before and after 200 ms of work), the counter's rate and step, a first touch of a fresh page, copying, filling and reading 64 KB, 8 MB and a large buffer, walks through memory that find the translation buffer's cost (`tlb-256p` against `tlb-4096p`) and memory's (`walk-rand-*`), a system call and a call to a thread of its own. |
| `pixels` | A fill, a half-transparent fill and a blend of 8 MB of pixels in the program's own memory and in a shared buffer, and a copy from one to the other: the loops a page paints and a compositor composes with. |
| `script` | JavaScript programs, each in a script domain of its own. Run as the unit `benchjs`. |
| `web` | A page's style, layout and paint, as the unit `benchweb`. Not built yet: the line says the unit could not be started. |

`script` and `web` start a unit through init, as `start` would; their
lines go to the system log, not to this console.

## Answers

`ok` with a record: `start` and `done`, the first and last lines, and
`results`, a table with one row a result (`group`, `case`, `value` in
thousandths of the `unit`, and the `line` as printed). `ok` with
nothing when only units were started.

The errors are `run`'s: the program is not in the system's store, or
could not be started.

## Reading the lines

- `clock-cold` and `clock-busy` are the clock the processor delivers,
  in MHz, before and after 200 ms of work: the second is higher when
  the clock is raised for load.
- `tlb-4096p` far above `tlb-256p` is the cost of missing the
  translation buffer; `walk-rand-*` is that and a miss to memory.
- `fill-8M-shm` or `blend-8M-shm` far above the same line for `own` would
  mean shared buffers are mapped uncached: they should match.
- On the development host, `zig build bench-host` prints the same lines,
  and `zig build benchcmp -- A B` compares two files of them, a serial
  log among them, case by case.

## Examples

```msh
bench
bench machine
bench pixels | get results | where value > 1000
bench list
```

## Needs

The shell's spawner (it runs the `bench` program from the system's
store, granted a log and the boot archive and nothing else). `script`
and `web` need the units `benchjs` and `benchweb` on this machine.

## See also

- [`run`](run.md), which `bench` uses.
- [`sensors`](sensors.md) for the temperature and the fan.
