# fmt-time

Write the time of day, now or at an instant, the way a locale writes it.

```sig
fmt-time [locale?: string, at?: int]
    -> ok string | err string
```

`fmt-time` asks the locale service for the time of day, written in a
locale's medium pattern: twelve hours with a day period or
twenty-four, as the locale does, in the session's time zone. Without
`at` it is the present moment, read from the system's clock; with it,
that instant (a time a notice is set for, a time kept in a file).

## Arguments

| Argument | |
|---|---|
| `locale` | Optional. A locale tag such as `de-DE`. Left out (or `""`), the session's locale. A tag the system has no data for uses the first locale of the same language. |
| `at` | Optional. An instant in Unix seconds (`(time-now).unix`, a scheduled notice's `due`). Left out, now. |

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
(notice-scheduled) | map { (fmt-time "" $it.due)? }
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
