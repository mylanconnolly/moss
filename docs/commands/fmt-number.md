# fmt-number

Write a number the way a locale writes it.

```sig
fmt-number [value: int | float, locale?: string]
    -> string
```

`fmt-number` asks the locale service to format a number: the
locale's grouping mark, its decimal mark and its minus sign. The
fraction is rounded to the most digits the locale shows, and trailing
zeros are dropped down to the fewest it shows.

## Arguments

| Argument | |
|---|---|
| `value` | The number, an `int` or a `float`. |
| `locale` | Optional. A locale tag such as `de-DE`. Left out, the session's locale. A tag the system has no data for uses the first locale of the same language. |

## Answers

The formatted text, a `string`.

The line stops with `fmt-number: no locale data` when the system has
nothing for the tag or its language, or the service did not answer.
A `value` that is not a number stops it with `fmt-number: a number
expected`.

## Examples

```msh
fmt-number 1234.56
fmt-number 1234.56 "de-DE"
let got = (fmt-number 1234.56 $tag)
echo ("loc " + $tag + ": " + (fmt-number 1234.5 $tag))
```

## Needs

The locale service's channel (`locale` in a unit's `give`): without
it the command does not exist. A session's top bar and Settings app
are given it, as is a script whose unit asks for it. The serial
system shell is not.

## See also

- [`fmt-int`](fmt-int.md) for a whole number.
- [`fmt-money`](fmt-money.md) for an amount in a currency.
- [`locales`](locales.md) for the tags the system knows.
- [`sessionlocale`](sessionlocale.md) to set the locale used when none is given.
