# fmt-int

Write a whole number the way a locale writes it.

```sig
fmt-int [value: int, locale?: string]
    -> string
```

`fmt-int` asks the locale service to format an integer: its digits in
the locale's groups, with the locale's grouping mark and minus sign.

## Arguments

| Argument | |
|---|---|
| `value` | The number, an `int`. |
| `locale` | Optional. A locale tag such as `de-DE`. Left out, the session's locale. A tag the system has no data for uses the first locale of the same language. |

## Answers

The formatted text, a `string`.

The line stops with `fmt-int: no locale data` when the system has
nothing for the tag or its language, or the service did not answer.
A `value` that is not an `int` stops it with `fmt-int: an integer
expected`.

## Examples

```msh
fmt-int 1234567
fmt-int 1234567 "de-DE"
echo ((fmt-int ($rows | len)) + " files")
```

## Needs

The locale service's channel (`locale` in a unit's `give`): without
it the command does not exist. A session's top bar and Settings app
are given it, as is a script whose unit asks for it. The serial
system shell is not.

## See also

- [`fmt-number`](fmt-number.md) for a number with a fraction.
- [`fmt-money`](fmt-money.md) for an amount in a currency.
- [`locales`](locales.md) for the tags the system knows.
