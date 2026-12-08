# limits

This shell's bounds on one line, and a change to them.

```sig
limits [change?: record]
    -> { loop_turns: int | nothing, list_items: int }
```

A shell keeps two bounds on what one line may do, so that a mistake at
a prompt comes back instead of running for ever:

| Limit | What it bounds | At a prompt |
|---|---|---|
| `loop_turns` | The turns of one `for` or `while`. | 100000 |
| `list_items` | The items of a list that is made whole: one bound with `let`, shown, sorted. A pipeline that takes items one at a time is not bounded by it. | 1000000 |

With no argument, `limits` answers them. Given a record, it changes
the ones named and answers them all as they now are. `null` for
`loop_turns` means no bound.

They are this shell's, until it ends. A script run as a program
(`run mshrun`, a unit) has no bound on its loops to begin with: a
program can be stopped, and a real one will pass any number.

A line that is running is also stopped by Ctrl-C, bound or no bound.

## Arguments

| Argument | |
|---|---|
| `change` | A record of the limits to change: `{ loop_turns: 5000000 }`. Left out, nothing changes. |

## Answers

A record of `loop_turns` (a number, or nothing for no bound) and
`list_items`. A name that is not a limit, and a value that is not a
number of 1 or more, are errors.

## Examples

```msh
limits
limits { loop_turns: 5000000 }
limits { loop_turns: null }
(limits).list_items
```

## Needs

A shell. A script run by `mshrun` does not have this command; its
loops are not bounded.

## See also

- [`range`](range.md)
- [Decisions and loops](../msh-control.md#for)
- [At the prompt](../msh-shell.md#stopping-a-line)
