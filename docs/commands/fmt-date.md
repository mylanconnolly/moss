# fmt-date

Write a date, today's or an instant's, the way a locale writes it.

```sig
fmt-date [locale?: string, width?: string, at?: int]
    -> ok string | err string
```

`fmt-date` asks the locale service for a date, written in a locale's
pattern, in the session's time zone. Without `at` it is today, read
from the system's clock; with it, the date of that instant.

## Arguments

| Argument | |
|---|---|
| `locale` | Optional. A locale tag such as `de-DE`. Left out, the session's locale. A tag the system has no data for uses the first locale of the same language. |
| `width` | Optional. `long` for the locale's long pattern. Left out, or any other word, the medium pattern. |
| `at` | Optional. An instant in Unix seconds. Left out, now. |

## Answers

`ok` with the date as a `string`.

`err no_clock` while the system does not know the time. `err
no_locale` when the system has no data for the tag or its language,
or the service did not answer.

## Examples

```msh
(fmt-date)?
match (fmt-date "ja-JP" "long") { ok $d => echo ("date ja: " + $d); err $e => echo ("date ja: (" + $e + ")") }
match (fmt-date "en-US" "medium") { ok $d => $d; err _ => "" }
```

## Needs

The locale service's channel (`locale` in a unit's `give`): without
it the command does not exist. A session's top bar and Settings app
are given it, as is a script whose unit asks for it. The serial
system shell is not.

## See also

- [`fmt-time`](fmt-time.md) for the time of day.
- [`date`](date.md) for the date as numbers, which needs no locale.
- [`sessionlocale`](sessionlocale.md) to set the locale used when none is given.
