# cpu

Report the processor's clock, voltage and throttling.

```sig
cpu
    -> ok { mhz: int, min_mhz: int, max_mhz: int, measured_mhz: int, spin_mhz: int, core_mv: int, under_voltage: bool, throttled: bool } | err no_firmware
```

`cpu` asks the board's firmware driver for the processor's clock and
its power state, and measures the clock once itself. The measuring
takes a moment: a short loop, run three times.

## Arguments

None.

## Answers

`ok` with a record:

- `mhz`: the clock as it is set, in MHz.
- `min_mhz`, `max_mhz`: the limits the firmware gives for it.
- `measured_mhz`: the clock as the firmware measures it.
- `spin_mhz`: the clock as this program finds it, by timing a loop
  that takes one cycle a turn. The best of three runs. 0 on a machine
  that is not aarch64.
- `core_mv`: the core voltage, in millivolts.
- `under_voltage`: `true` when the firmware has seen under-voltage.
- `throttled`: `true` when the firmware has capped or throttled the
  clock.

`err no_firmware` when the program holds no firmware driver, or the
driver did not answer either question.

## Examples

```msh
(cpu)?
(cpu)? | get measured_mhz
match (cpu) { ok $c => $c.throttled; err _ => false }
```

## Needs

The channel of the board's firmware driver (`firmware` in a unit's
`give`). The serial system shell is given it where the board has such
a driver. A script run by `mshrun` is not wired to it and always gets
`err no_firmware`.

## See also

- [`sensors`](sensors.md) for temperature, fan and power readings.
- [`burn`](burn.md) to load the cores and watch the clock.
- [`screen`](screen.md), the other question for the firmware.
