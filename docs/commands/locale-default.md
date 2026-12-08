# locale-default

Tell the session's current locale.

```sig
locale-default
    -> string
```

`locale-default` asks the locale service which locale a `fmt-`
command uses when it is given none. That is the tag last set with
`sessionlocale`, or `en-US` when none is set.

## Arguments

None.

## Answers

The tag, a `string`. When the service does not answer, the answer is
`en-US`.

## Examples

```msh
locale-default
let was = (locale-default)
(locale-default) == "de-DE"
```

## Needs

The locale service's channel (`locale` in a unit's `give`): without
it the command does not exist. A session's top bar and Settings app
are given it, as is a script whose unit asks for it. The serial
system shell is not.

## See also

- [`sessionlocale`](sessionlocale.md) to change it.
- [`locales`](locales.md) for the tags it can be.
