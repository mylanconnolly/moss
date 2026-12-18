# url-shown

Say how an address is shown: who it talks to, and how safely.

```sig
url-shown [url: string, options?: record]
    -> { text: string, strong_from: int, strong_to: int, cue: secure | insecure | exception | file | internal | none, host: string, site: string, userinfo: string, idn: none | unicode | ascii }
```

`url-shown` answers how the browser's address field shows a URL when
it is not being edited: the text from its scheme, the registrable
domain (the part of the host a registrar sold, `example.co.uk` of
`www.shop.example.co.uk`) as a range of bytes to make stand out, and
what the scheme means.

- `cue` is `secure` (https), `insecure` (http, and anything else
  with no protection), `exception` (https whose certificate was
  accepted by exception: asked for with `exception: true`; moss makes
  no such exception yet), `file`, `internal` (`about:`) or `none` (no
  address).
- A user name before the host (`https://bank.example@evil.example/`)
  is taken out of `text` and answered as `userinfo`, so it is never
  shown as if it were the host.
- A long chain of subdomains is shown with its leftmost labels as
  `…`; the registrable domain is never elided.
- A host label in punycode (`xn--…`) is shown decoded only when every
  label of the host is in one script and every such script is in
  `scripts` (Common characters, digits and hyphens count for every
  script); otherwise the host stays ASCII and `idn` says `ascii`.

The registrable domain is found with a partial table of the common
multi-label public suffixes (`co.uk`, `com.au`, `github.io`, …): moss
does not carry the full Public Suffix List, and a suffix it does not
know is taken to be the host's last label.

## Arguments

| Argument | |
|---|---|
| `url` | The address, as a page reports it. |
| `options` | A record: `scripts`, the scripts the reader's locale writes in, by name (`["latin", "cyrillic"]`; `["latin"]` if left out), and `exception`. |

## Answers

A record `{ text, strong_from, strong_to, cue, host, site, userinfo, idn }`.
`strong_from` and `strong_to` are byte offsets into `text` (equal when
there is no host).

## Examples

```msh
url-shown "https://www.shop.example.co.uk/basket"
(url-shown "https://bank.example@evil.example/").userinfo
url-shown "https://xn--80ak6aa92e.example/" { scripts: ["latin"] }
```

## Needs

Nothing.

## See also

- [`url-typed`](url-typed.md), [`url-suggest`](url-suggest.md).
