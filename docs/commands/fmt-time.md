# fmt-time

Write the time now the way a locale writes it.

```sig
fmt-time [locale?: string]
    -> ok string | err string
```

`fmt-time` asks the locale service for the time of day now, written
in a locale's medium pattern: twelve hours with a day period or
twenty-four, as the locale does. It takes no time: it always formats
the present moment, read from the system's clock in UTC.

## Arguments

| Argument | |
|---|---|
| `locale` | Optional. A locale tag such as `de-DE`. Left out, the session's locale. A tag the system has no data for uses the first locale of the same language. |

## Answers

`ok` with the time as a `string`.

`err no_clock` while the system does not know the time. `err
no_locale` when the system has no data for the tag or its language,
or the service did not answer.

## Examples

```msh
(fmt-time)?
match (fmt-time "en-US") { ok $t => $t; err _ => "" }
match (fmt-time) { ok $t => echo ("time: " + $t); err $e => echo ("time: (" + $e + ")") }
```

## Needs

The locale service's channel (`locale` in a unit's `give`): without
it the command does not exist. A session's top bar and Settings app
are given it, as is a script whose unit asks for it. The serial
system shell is not.

## See also

- [`fmt-date`](fmt-date.md) for the date.
- [`date`](date.md) for the time as numbers, which needs no locale.
- [`sessionlocale`](sessionlocale.md) to set the locale used when none is given.
