# site-lists

The machine's lists of known-bad sites, each with its state.

```sig
site-lists
    -> [{ name: string, url: string, format: hosts | domains | adblock | urls, category: malware | phishing | scam | threat | other, state: none | loaded | off, enabled: bool, custom: bool, fetching: bool, entries: int, lines: int, skipped: int, fetched_s: int, checked_s: int, next_s: int, failures: int, fetches: int, last_error: string, licence: string }]
```

Every list in the list service's table, and every list an
administrator added (`custom`). `state` is `loaded` when it answers,
`none` when it is on and nothing of it has arrived, `off` when it is
off. `entries` is how many distinct entries the loaded generation has,
of `lines` read, `skipped` of them not taken (a comment counts as
neither). `fetched_s` is when that generation was fetched, `checked_s`
when the source was last asked (a "not modified" counts) and `next_s`
when it will be next, all Unix seconds (0: never). `failures` counts
the fetches that failed since the last that did not, and `last_error`
says why the last one failed. `fetches` counts the fetches finished
since the service started, whatever came of each: it moves only once
the outcome answers, so a script that asked
[`site-lists-update`](site-lists-update.md) waits for it to move. `licence` is the table's note of the
source's terms.

A program given no list service gets an empty table.

## Examples

```msh
site-lists | select name state entries failures
site-lists | where enabled | where state != "loaded" | get last_error
```

## Needs

The list service's asking end or its control end.

## See also

- [`site-list-enable`](site-list-enable.md), [`site-lists-update`](site-lists-update.md).
- [Known-bad sites](../sitecheck.md).
