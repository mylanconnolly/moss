# timezones

List the time zones the system knows.

```sig
timezones [phrase?: string]
    -> record
```

`timezones` answers the zones in the system's copy of the IANA time
zone database: one for each region of the world whose clocks have
agreed since 1970, and `UTC`. With a phrase it answers only the
zones whose names hold it, in either case, which is how a list of
three hundred is searched.

## Arguments

| Argument | |
|---|---|
| `phrase` | Optional. Part of a zone's name: `chicago`, `Europe/`, `kol`. |

## Answers

A record: `tzdata`, the database's release (`2026f`), and `zones`, a
list of names in alphabetical order.

When the system has no time zone data the line stops with
`timezones: no time zone data`.

## Examples

```msh
(timezones).zones | len
(timezones "chicago").zones
(timezones).tzdata
```

## Needs

The locale service.

## See also

- [`sessionzone`](sessionzone.md) to choose one.
