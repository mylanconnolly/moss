# ps

List the running domains, as a table.

```sig
ps
    -> [{ id: int, name: string, state: alive | dying | dead, threads: int, kobj_kb: int, kobj_max: int, user_kb: int, user_max: int }]
```

`ps` asks the kernel for its record of each domain and answers them
as a table. A domain is what a program runs in: every service,
driver, shell and app is one.

## Arguments

None.

## Answers

A table, one row for each domain:

- `id`: the domain's number.
- `name`: its name, up to 16 characters.
- `state`: `alive`, `dying` or `dead`.
- `threads`: how many threads it has.
- `kobj_kb` and `kobj_max`: kernel-object memory in use and its
  limit, in KB.
- `user_kb` and `user_max`: user memory in use and its limit, in KB.

It is a plain value, not a result. The line fails if the kernel
refuses the question.

## Examples

```msh
ps
ps | sort-by user_kb --desc | first 5
ps | where state != alive
ps | where user_kb * 10 > user_max * 9 | select name user_kb user_max
ps | get threads | reduce 0 { $acc + $it }
```

## Needs

The shell, through the spawner capability its unit grants it. Both
the system's shell and a session's shell hold one.

## See also

- [`mem`](mem.md) for the machine as a whole.
- [`svc`](svc.md) for the same programs seen as units.
- [`domain-rows`](domain-rows.md), [`cpu`](cpu.md) for other readings of the same ledger.
- [`where`](where.md), [`sort-by`](sort-by.md) for what to do with the table.
