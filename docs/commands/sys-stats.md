# sys-stats

The machine's memory, cores, load and uptime, as a record.

```sig
sys-stats
    -> record
```

`sys-stats` asks this program's init for the machine's figures. The
loads are rates over the time since the previous call in this program,
so the first call reports zero load. Each call adds one reading to the
two histories, which hold the last 60.

A session's init answers for the whole machine: these figures name no
domain.

## Arguments

None.

## Answers

A record. `total_mb`, `used_mb` and `free_mb` are memory. `cores` is the
number of cores and `uptime_s` the seconds since boot. `cpu_pm` is the
load averaged over the cores and `cores_pm` a list with each core's
load, all in thousandths of one core. `cpu_history` and `mem_history`
are lists of up to 60 past readings, newest last, in thousandths: of
load, and of memory in use.

Three fields are text ready to show: `cpu_text` such as `3.1%`,
`mem_text` such as `412 / 8192 MB`, and `machine_text` with the cores
and the uptime.

When init cannot be asked, or the program has no init channel,
`sys-stats` is an error that stops the line.

## Examples

```msh
let m = (sys-stats)
$m.mem_text
echo ((str $m.cores) + " cores, up " + (str $m.uptime_s) + " s")
$m.cores_pm | map { $it / 10 }
```

## Needs

Init's channel, which a unit is given with `{ tag: init, self: true }`.
The shells and the desktop's apps have it. Any init answers, a session's
included.

## See also

- [`unit-rows`](unit-rows.md) for what each unit costs; [`domain-rows`](domain-rows.md) for every domain.
- [`mem`](mem.md) and [`cpu`](cpu.md) at a shell.
