# locales

List the locales the system has data for.

```sig
locales
    -> record
```

`locales` asks the locale service what its database holds: which
release of the CLDR data it was made from, and the tag of every
locale in it.

## Arguments

None.

## Answers

A record:

- `cldr`: the release of the data, a `string`.
- `locales`: a list of locale tags, such as `en-US`.

The line stops with `locales: no locale data` when the service has
none to list, and with `locales: the locale service did not answer`
when it is gone.

## Examples

```msh
let names = (locales)
echo ("locale: CLDR " + $names.cldr)
(locales) | get locales | len
(locales) | get locales | where $it == "de-DE"
```

## Needs

The locale service's channel (`locale` in a unit's `give`): without
it the command does not exist. A session's top bar and Settings app
are given it, as is a script whose unit asks for it. The serial
system shell is not.

## See also

- [`sessionlocale`](sessionlocale.md) to choose one for the session.
- [`fmt-number`](fmt-number.md), [`fmt-money`](fmt-money.md) and [`fmt-date`](fmt-date.md), which take these tags.
