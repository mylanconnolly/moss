# sensors

Read the machine's sensors, as a table.

```sig
sensors [kind?: string]
    -> ok [{ name: string, kind: string, value: float, unit: string, from: string }] | err no_sensors
```

`sensors` asks every sensor driver the program was given for every
reading it has, and puts them in one table. Each call measures again.

## Arguments

| Argument | |
|---|---|
| `kind` | Keep only readings of this kind: `temp`, `fan`, `duty`, `voltage`, `current` or `power`. Left out, or `all`, every reading. |

## Answers

`ok` with a table, a row a reading:

- `name`: what is measured, as its driver names it.
- `kind`: one of the six kinds above.
- `value`: the amount, to the thousandth.
- `unit`: `C` for `temp`, `rpm` for `fan`, `%` for `duty`, `V` for
  `voltage`, `A` for `current`, `W` for `power`.
- `from`: the driver that said so.

When the drivers have no reading of the kind asked for, the table is
empty and still has its columns.

`err no_sensors` when the program holds no sensor driver. A `kind`
that is not one of the words above stops the line with `sensors: kind
expected: all, temp, fan, duty, voltage, current or power`.

## Examples

```msh
(sensors)?
(sensors temp)? | sort-by value --desc
(sensors fan)? | get value
match (sensors) { ok $rows => ($rows | len); err _ => 0 }
```

## Needs

The channels of the drivers that measure something (`sensors` in a
unit's `give`, up to four). The serial system shell is given the
thermal driver and the firmware driver where the board has them. A
script run by `mshrun` is not wired to them and always gets `err
no_sensors`.

## See also

- [`cpu`](cpu.md) for the clock, the core voltage and throttling.
- [`burn`](burn.md) to load the cores and watch the readings move.
- [Devices and drivers](../drivers.md).
