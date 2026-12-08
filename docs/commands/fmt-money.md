# fmt-money

Write an amount of money the way a locale writes it.

```sig
fmt-money [value: int | float, currency: string, locale?: string]
    -> string
```

`fmt-money` asks the locale service to format an amount in a
currency. The amount is rounded to the currency's number of fraction
digits, and the currency's symbol is put before or after it, with or
without a space, as the locale does.

A currency code the locale has no entry for is not an error. The
locale's own default currency is used in its place. Where the locale
has none either, the code itself stands as the symbol, with two
fraction digits.

## Arguments

| Argument | |
|---|---|
| `value` | The amount, an `int` or a `float`. |
| `currency` | The currency's code, such as `USD` or `EUR`. |
| `locale` | Optional. A locale tag such as `de-DE`. Left out, the session's locale. A tag the system has no data for uses the first locale of the same language. |

## Answers

The formatted text, a `string`.

The line stops with `fmt-money: no locale data` when the system has
nothing for the tag or its language, or the service did not answer.
A `value` that is not a number stops it with `fmt-money: a number
expected`, and a `currency` that is not a string with `fmt-money: a
currency code expected`.

## Examples

```msh
fmt-money 1234.56 "USD"
fmt-money 1234.56 "EUR" "de-DE"
echo ("money: " + (fmt-money 1234.56 "USD" "en-US") + " " + (fmt-money 1234.56 "JPY" "ja-JP"))
```

## Needs

The locale service's channel (`locale` in a unit's `give`): without
it the command does not exist. A session's top bar and Settings app
are given it, as is a script whose unit asks for it. The serial
system shell is not.

## See also

- [`fmt-number`](fmt-number.md) for a number without a currency.
- [`locales`](locales.md) for the tags the system knows.
- [`sessionlocale`](sessionlocale.md) to set the locale used when none is given.
