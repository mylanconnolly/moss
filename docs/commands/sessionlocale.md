# sessionlocale

Set the locale the whole session formats with.

```sig
sessionlocale [tag?: string]
    -> ok string | err string
```

`sessionlocale` tells the locale service which locale to use when a
`fmt-` command is given none. The service is shared, so the change
reaches every program that formats through it, the top bar's clock
among them. The service writes the new locale to the log.

With no tag, or an empty one, the choice is cleared and the built-in
`en-US` applies again.

## Arguments

| Argument | |
|---|---|
| `tag` | Optional. A locale tag such as `de-DE`. The system must have data for it or for its language. Left out, the session goes back to `en-US`. |

## Answers

`ok` with the tag that was set, or `en-US` when the choice was
cleared.

`err no_locale` when the service refused: the system has no data for
the tag or its language, or the tag is longer than 24 bytes.

When the service does not answer at all the line stops with
`sessionlocale: the locale service did not answer`.

## Examples

```msh
(sessionlocale "de-DE")?
match (cat "conf/locale.msh") { ok $l => { sessionlocale ($l | from-data | get "locale") }; _ => null }
match (sessionlocale $choice) { ok $t => ("Now " + $t); err _ => "No data for that locale." }
sessionlocale
```

## Needs

The locale service's channel (`locale` in a unit's `give`): without
it the command does not exist. A session's top bar and Settings app
are given it, as is a script whose unit asks for it. The serial
system shell is not.

## See also

- [`locale-default`](locale-default.md) to read it back.
- [`locales`](locales.md) for the tags that can be set.
- [`sessionfont`](sessionfont.md), the same idea for type and appearance.
