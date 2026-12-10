# sessionzone

Set the time zone the whole session shows dates and times in.

```sig
sessionzone [zone?: string]
    -> ok string | err string
```

`sessionzone` tells the locale service which place's clocks to use.
From then on `fmt-date`, `fmt-time` and `time-now` answer in that
zone, for every program that asks the service, the top bar's clock
among them. The service writes the zone to the log.

A zone is a place, named as the IANA time zone database names it
(`America/Chicago`, `Asia/Kolkata`), and not a number of hours.
Where the clocks change with the seasons the system knows when, for
past years and future ones, so nothing needs setting twice a year.

With no name, or an empty one, the session goes back to UTC.

## Arguments

| Argument | |
|---|---|
| `zone` | Optional. A zone's name, spelled as [`timezones`](timezones.md) lists it. Left out, the session shows UTC. |

## Answers

`ok` with the zone that was set, or `UTC` when it was cleared.

`err no_zone` when the system's time zone data has no zone of that
name, or has no time zone data at all.

When the service does not answer the line stops with
`sessionzone: the locale service did not answer`.

## Examples

```msh
(sessionzone "Europe/Lisbon")?
match (cat "conf/timezone.msh") { ok $t => { sessionzone ($t | from-data | get "zone") }; _ => null }
sessionzone
```

## Needs

The locale service, which a session's programs are handed. The serial
console's shell has none, and shows UTC.

## See also

- [`timezones`](timezones.md) for the zones there are.
- [`time-now`](time-now.md) for the instant in the session's zone.
- [`sessionlocale`](sessionlocale.md), the same for language.
