# Known-bad sites

## In one breath

The machine can keep lists of sites known to serve malware or phishing,
fetched from public sources an administrator chooses, and a browser
asks it before it opens a page: "is this site on a list, and which?"
The lists stay on the machine; nothing about the pages you visit leaves
it. Separately, the machine's name resolution can be pointed at a
resolver that refuses such names itself, such as Quad9. Both are off
until an administrator turns them on, and both say so when they are
off, rather than letting every site look fine.

## Two layers

**A filtering resolver.** In Settings, under Network, "Name
resolution" chooses whose resolvers the machine asks: the network's
(from DHCP), Quad9, Cloudflare for Families, or your own. Quad9 and
Cloudflare for Families refuse names their operators know to be bad. It
is the administrator's choice and changes the machine's resolvers for
everyone, at once. Whatever is chosen is asked alone: if Quad9 does not
answer, names do not resolve, and the network's resolver is not asked
instead (that would silently drop the protection). How it works, and
how a refused name is told from one that does not exist: [Networking,
Names](networking.md#names).

**Lists kept on the machine.** The list service, `sitecheck`, fetches
each list an administrator turned on, by https, once a day, and keeps
it compiled in its own folder (`state/sitecheck`). A question is
answered from memory in well under a microsecond of the service's time.

## Who holds what

| Who | Holds | Can |
|---|---|---|
| `sitecheck` (the service) | a network view, its own folder `state/sitecheck` read-write, the assets tier read-only (the trust roots), its table of sources read-only | fetch its lists, keep them, answer |
| a browser (any session's) | the asking end | ask about a host or URL, read the lists' state |
| an administrator's Settings or script | the asking end and the control end | also turn lists on and off, add and remove its own, update now |

The asking end cannot make the service fetch, read or write anything;
a program asking to turn a list on through it is refused by the service
(`denied`). The kernel is not involved beyond the channels. On the
desktop the service's network view is unrestricted, because the sources
are named hosts behind content networks whose addresses change and the
network service's narrow view allows one address; a view that allows a
list of hosts is owed (ROADMAP).

## The lists on offer

`boot/conf/sitecheck/lists.msh` is the table. Every list is **off**.
The terms are as last known when the table was written, without
checking them online; **confirm each list's terms before you turn it
on**, in particular whether they allow an operating system to fetch it
automatically.

| Name | Source | Format | Category | Terms as last known |
|---|---|---|---|---|
| `urlhaus-hosts` | abuse.ch URLhaus, host file | hosts | malware | CC0; abuse.ch has since asked API users for an Auth-Key |
| `urlhaus-urls` | abuse.ch URLhaus, recent URLs | urls | malware | CC0 |
| `openphish` | OpenPhish community feed | urls | phishing | free; use in a product not known to be allowed |
| `phishing-database` | Phishing.Database, active domains | domains | phishing | MIT |
| `blocklistproject-phishing` | The Block List Project | domains | phishing | Unlicense |
| `blocklistproject-malware` | The Block List Project | domains | malware | Unlicense |
| `blocklistproject-scam` | The Block List Project | domains | scam | Unlicense |
| `hagezi-tif` | hagezi's Threat Intelligence Feeds | adblock | threat | GPL-3.0 |
| `stevenblack-hosts` | StevenBlack's unified hosts | hosts | threat | MIT; its sources' own terms apply |

An administrator can add a list of their own: a name, an https URL, its
format and category (`site-list-add`).

## How an entry matches

By the list's format, never by the entry:

- **hosts** (`0.0.0.0 host`, `127.0.0.1 host`): that host exactly.
- **domains** (a name a line, `*.name` too): the name and every name
  under it.
- **adblock**: only `||host^` rules, as domains; every other rule
  (paths, options, exceptions, element hiding) is skipped and counted.
- **urls**: the URL's host and path: the URL itself, its path without
  the query, and its leading folders, as Safe Browsing forms its
  candidates. A list of URLs never blocks a whole host because one of
  its pages is listed.

A name in Unicode is asked, and listed, in its punycode form; a list's
entry in Unicode is skipped and counted. A suffix match looks at the
host and the names above it down to two labels (`a.b.evil.example` asks
`evil.example`, never `example`); there is no public-suffix list.

## Updating

Each list is fetched once a day (a tenth either way, at random, so
machines do not all ask at once), with the last answer's ETag and date,
so an unchanged list costs a `304`. A list must come by https and be at
most 64 MB. A fetch that fails is tried again after five minutes,
doubling each time, and the list loaded before it keeps answering; its
status says how old it is and why the last fetch failed. A new list is
compiled beside the old one and written to a new file that takes the
old one's name only when it is whole: a crash at any point leaves one
or the other, never a torn file, and a file that does not verify is
never answered from.

## Commands

`site-check HOST-OR-URL` answers `{ verdict, list, category, age_s,
why, loaded, enabled }`: `clean` (on none of the lists asked; `loaded`
of `enabled`), `listed` (on `list`, of `category`, fetched `age_s`
seconds ago), or `unavailable` with `why`: `no-lists-enabled`,
`not-loaded-yet`, or `not-given` (this program was given no list
service: it is unprotected). `site-lists` is every list's state.
`site-list-enable NAME true|false`, `site-list-add { name, url, format,
category, licence }`, `site-list-remove NAME` and `site-lists-update
[NAME]` are the control end's.

```msh
site-list-enable phishing-database true
site-check "https://login.example/verify"
site-lists | select name state entries fetched_s last_error
```

## The numbers

Two million names compile to a 16 MB file and 16 MB of memory (eight
bytes a name). On the development machine (`zig build bench`):
compiling them from text takes 0.35 s, and a question of a host three
labels deep takes about 0.4 µs; one key's search 88 ns. Under emulation
(the `sitecheck` drill), the same two million names arrive, compile and
are written in about five seconds, and one key's search takes about a
microsecond. The service's memory is a fixed region of three million
entries, 24 MiB, which its budget states. See DESIGN, "Known-bad sites".

## Limits

- The browser's warning page is the browser's (the seam is
  `site-check`); this page is about the service.
- Path-level matching only for URL lists; a domain list's entry is a
  whole domain.
- No public-suffix list; no Unicode-to-punycode conversion of entries.
- On the desktop the service may connect anywhere; a narrower view is
  owed.
- A blocked name from Quad9 is an NXDOMAIN, indistinguishable from a
  name that does not exist.
