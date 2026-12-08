# mem

Report free and total memory, cores and uptime.

```sig
mem
    -> { free_mb: int, total_mb: int, cores: int, uptime_s: int }
```

`mem` asks the kernel for four numbers about the whole machine and
answers them as one record.

## Arguments

None.

## Answers

A record:

- `free_mb`: physical memory not in use, in MB.
- `total_mb`: physical memory in all, in MB.
- `cores`: processor cores online.
- `uptime_s`: seconds since the kernel started.

It is a plain value, not a result. The line fails if the kernel
refuses the question.

## Examples

```msh
mem
mem | get free_mb
let m = (mem); $m.total_mb - $m.free_mb
if ($m.free_mb < 64) { "low on memory" }
```

## Needs

The shell, through the spawner capability its unit grants it. Both
the system's shell and a session's shell hold one.

## See also

- [`ps`](ps.md) for memory by domain.
- [`sys-stats`](sys-stats.md) for more of the kernel's counters.
- [`df`](df.md) for room on the volume.
