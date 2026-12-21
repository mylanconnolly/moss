# Networking

## In one breath

Networking in moss is a service like any other. One userspace program,
`netsvc`, holds the network card's driver and a deliberately small
TCP/IP stack, and every other program reaches the network only through
a **network view** it was handed — a capability that says which
destinations it may talk to. A sandboxed program can be given a view
that allows exactly one address and port and nothing else: it cannot
listen, cannot ping, cannot widen its own reach. Addresses are always
IPv6-shaped, with IPv4 carried inside, so there is no second code path
to fossilize. The stack is just big enough for moss's own needs — the
multi-node fabric and the drills — and says so.

## How it works

### One process: driver and stack

`netsvc` is a single domain that receives the virtio-net device
capability over its boot channel, drives it, and serves the network
protocol to clients over one channel. There is no separate driver
process: frames come off the device's receive queue, go through the
stack, and land in sockets, all in the same address space.

```mermaid
flowchart LR
  A["client program\n(echosrv, fabsvc, a sandboxed child)"] -- "NetReq over its view\n(badge = which view)" --> N["netsvc\nviews · sockets · TCP · ARP/NDP · ICMP"]
  N -- "virtio-net queues\n(8 rx, 4 tx descriptors)" --> D["virtio-net device\n(MSI-X interrupt as a notification)"]
  D --- W["the wire: slirp in the drills,\na shared hub in the fabric drill"]
  N -. "loopback: own address, ::1, 127/8\nnever touches the device" .-> N
```

The device signals through a notification the service binds to its
serving thread, so a blocked `recv` on the protocol channel is
interrupted when frames arrive; the service drains the receive queue,
reclaims sent frames, runs the retransmission scan, and goes back to
serving.

### Addresses: IPv6-native, IPv4 mapped

Every address in the protocol is 128 bits, carried as two words. An
IPv4 destination is written as a v4-mapped IPv6 address
(`::ffff:a.b.c.d`), so `tcp_connect` and `ping` have one shape for
both families, and on the wire the stack speaks whichever the address
calls for: ARP and IPv4 for a mapped address, NDP, ICMPv6 and IPv6
otherwise. Destinations that are the node's own address, `::1`, or
anything in `127/8` are short-circuited: the segment is fed straight
back into the stack, so two programs on one node speak real TCP
without a frame ever reaching the device.

### Interfaces (2026-09-17)

The service drives every NIC it is given — `device: net` with an index
in the unit file, the second and later ones `optional: true` so a
machine with one NIC boots the same unit — as **interfaces** `net0`,
`net1`, … Each has its own queues, MAC, addresses, gateways, resolvers
and a neighbour cache; the stack above (sockets, names, TLS) is shared.
A destination is **routed** by prefix: an interface it is on-link for
takes it (the next hop is the destination itself), else the first
interface with a gateway of the right family (the next hop is the
gateway); a next hop's MAC comes from the interface's neighbour cache,
asked for by ARP or neighbour solicitation when unknown (at most twice
a second; the frame that needed it is dropped and the protocol above
retries — a SYN's retransmit, a query's retry). A connection keeps the
address it was made with, so a socket on `net1` speaks as `net1` for
its whole life even if a default route later prefers `net0`.

The unit file's argument still picks the **mode**, which is the first
interface's default configuration:

| Mode | `net0` | Gateways | Used by |
|---|---|---|---|
| slirp (node 0) | `10.0.2.15/24`, `fec0::15/64` | `10.0.2.2` (ARP) and `fec0::2` (NDP), resolved before serving anyone | the net drill, the shell boot |
| cluster (node N) | `10.77.0.N/24`, `fdcc::N/64` | none on the segment: its prefixes are on-link, delivered to the broadcast MAC; a leased NIC beside it (the desktop's third) is the way out for everything else | the fabric (`net-cluster.msh`, node 1; a guest node joins as 2) |

Every interface asks for a **DHCP** lease unless the settings say
otherwise — the first NIC's slirp mode is a DHCP default too, since
QEMU's user network serves one and hands out `10.0.2.15` first, so the
drills see the address they always did; cluster mode stays static. The
client is the RFC 2131 half a host needs: DISCOVER broadcast from
`0.0.0.0` with the BROADCAST flag (an interface with no address can
hear a broadcast answer), the first OFFER's address REQUESTed, the ACK's
address, mask, router, resolvers and lease applied; at half the lease a
unicast REQUEST to the server renews, at seven eighths a broadcast one
rebinds, and an expired lease takes the address with it and starts
over. Retransmits back off from a second to sixteen on the service's
tick, and the service does not serve its first client until the first
interface is bound (ten seconds at most, then it serves anyway). A
lease's resolvers come after the settings' explicit ones, unless the
settings choose whose resolvers are asked (`resolver:`, under Names). Configuration
comes from the settings file — the archive's `conf/net.msh`, then, when the
unit holds a `conf` view, the persisted `conf/app/net.msh` Settings
writes, whose entries win — keyed by MAC:

```msh
{ resolvers: [::1, 10.0.2.3]
  interfaces: [ { mac: "52:54:00:12:34:57", mode: static,
                  address: "10.0.3.15/24", gateway: "10.0.3.2" } ] }
```

and, live, from the **control endpoint**: `iface_count`,
`iface_status { iface }` (an `IfaceStatus` record into the view's
buffer: name, MAC, flags, mode, addresses, prefixes, gateways,
resolvers, lease, frame counters — any view may ask) and
`iface_configure { iface }` (an `IfaceConfig` from the buffer — only
the control view, minted at start and handed to the supervisor with
`ready`, given on as `{ tag: net_control, unit: net, control: true }`).
A session's Settings gets it from the session manager only for an
administrator. In the language: `net-ifaces` lists the interfaces as
records and `net-configure INDEX { mode, address, gateway, address6,
gateway6, resolvers }` applies one; `net-admin` says whether the program
may. The `netconf` drill boots two NICs on two user networks, sees both
leased, configures the second statically, echoes over both segments,
takes it down, leases it again, and writes the settings file; a second
boot of its disk reads the file and brings the second NIC up static.

**Settings.** The desktop's Settings app has a Network tab: every
interface with its mode, address and gateway; selecting one shows its
MAC, lease and resolvers, a DHCP / Static switch, and for Static the
address (`a.b.c.d/prefix`), gateway and resolver fields, seeded with
what the interface has now. Apply configures the interface live over
the control endpoint and saves every interface's entry to
`conf/app/net.msh` through the admin-gated `sysconf-write`, synced.
The session manager hands every GUI session the service's view (for
the status) and only an administrator's session the control endpoint;
anyone else sees the tab read-only, with "An administrator manages
network settings." The `guishell` drill applies a static address as
alice and reads the service's reconfiguration and the save; the
`guishellro` drill checks bob sees no Apply. The interactive desktop
(`zig build run-gui -Dgui-profile=guishell`) boots with three NICs: two
on a hub (the cluster segment — net0 static 10.77.0.1, the fabric's
node address; the second is a guest node's, which the network service
leaves alone) and one on QEMU's user network (DHCP, 10.0.2.15), so the
tab shows both kinds; the disk image keeps what Settings applies across
runs.

### Network views

Access is a badged channel capability, exactly like a filesystem view:
the badge selects, inside `netsvc`, a **view** — unrestricted, or
*filtered* to one destination address and port. A filtered view may
connect to that destination and nothing else; it may not listen, ping,
or derive. Only an unrestricted view can `derive` a filtered one, and
the reply carries the new capability. Init does this for a unit whose
file says `{ tag: net, netview: net, allow: 10.0.2.100, port: 9000 }`:
it asks the `net` unit to derive a view for that destination and hands
the result to the program. Without `allow:` the derived view is a
clone of the unrestricted one.

```mermaid
flowchart TD
  U["netsvc's root view\n(badge 0, unrestricted)"] -- "derive(::, 0)\nfrom a unit file with netview: net" --> C["an unrestricted view\n(echosrv, echocli, fabsvc)"]
  U -- "derive(10.0.2.100, 9000)\nfrom a unit file with allow: … port: …" --> F["a filtered view\nconnect to 10.0.2.100:9000 only\nno listen · no ping · no derive"]
  C -- "derive" --> F2["another filtered view"]
  F -. "derive → denied" .-> F
```

Every socket belongs to the view that created it; a request naming a
socket through a different view is refused as `bad`. When the last
capability carrying a view's badge dies, the kernel tells `netsvc`
(`client_dead`): the view's sockets are closed as if the client had
asked — a FIN goes out where a connection stood — its buffer is
unmapped, and the slot is free again.

### Sockets and the protocol

A view first attaches a shared buffer (`attach_buf`); payloads travel
through it. The operations are `tcp_listen`, `tcp_connect`,
`tcp_status`, `tcp_accept`, `tcp_send`, `tcp_recv`, `tcp_close`,
`ping` and `ping_check`, `derive`, and `watch`. Nothing blocks inside
the service: an operation that cannot complete now answers
`would_block`, and the client either polls or arranges to be told.
Being told is `watch`: the client attaches a notification to a socket
as its **doorbell**, and the service rings it on every change — data
arrived, the peer closed, a connection is waiting to be accepted, a
retransmission gave up. A client that binds that notification to its
serving thread sleeps in its own `recv` and is interrupted when there
is news, which is how the fabric service waits on its peers without
ticking.

```mermaid
sequenceDiagram
  participant C as client
  participant N as netsvc
  participant P as peer
  C->>N: attach_buf (+ buffer cap)
  C->>N: tcp_connect(addr, port)
  N-->>C: num(sock)
  N->>P: SYN
  C->>N: watch(sock) (+ notification cap)
  P->>N: SYN+ACK
  N->>P: ACK
  N-->>C: doorbell rings
  C->>N: tcp_status(sock) → established
  C->>N: tcp_send(sock, len) data in the buffer
  N->>P: PSH+ACK … PSH+ACK (as many segments as the peer's window allows)
  P->>N: ACK (cumulative)
  P->>N: data
  N->>P: ACK
  N-->>C: doorbell rings
  C->>N: tcp_recv(sock, len) → num(n), data in the buffer
  C->>N: tcp_close(sock)
  N->>P: FIN+ACK
```

TCP is windowed. Each socket has a 4 KB send ring: `tcp_send` queues
its payload whole (or answers `would_block` when the ring cannot take
all of it — never a torn message) and the stack sends as many segments
as the peer's advertised window allows, each at most the MSS the peer
announced in its SYN (we announce 1440 and accept up to that; 536
without an option). A cumulative ACK frees the ring and opens the
window for more. Receive is in-order only, into an 8 KB buffer whose
free space is the window we advertise; a segment that is not the next
expected byte is dropped and the sender's retransmission covers it.
Retransmission is per connection, driven by the tick and by every
interrupt: the oldest unacknowledged thing — the SYN, the first
in-flight segment, or the FIN — goes out again when its timer expires,
starting at a fifth of a second and doubling to a ceiling of 3.2 s;
after eight retries the socket is closed and its doorbell rung. A
closed socket lingers in the stack, unreachable by its client, until
its FIN is acknowledged or gives up, so queued data and the FIN behind
it are delivered even when the program has moved on.

```mermaid
stateDiagram-v2
  [*] --> closed
  closed --> listen: tcp_listen
  closed --> syn_sent: tcp_connect (SYN sent)
  listen --> syn_rcvd: SYN arrives, a child socket is made (SYN+ACK sent)
  syn_rcvd --> established: ACK arrives (the listener's doorbell rings)
  syn_sent --> established: SYN+ACK arrives (ACK sent)
  established --> close_wait: FIN arrives (peer_closed)
  established --> closed: RST, or 8 retransmits
  established --> lingering: tcp_close (queued data, then the FIN; the client's number is gone)
  close_wait --> closed: RST, or 8 retransmits
  close_wait --> lingering: tcp_close
  lingering --> [*]: the FIN acknowledged, or 8 retransmits
  syn_sent --> closed: RST or 8 retransmits
  syn_rcvd --> closed: RST or 8 retransmits
```

A listener keeps a small **backlog** of connections that completed the
handshake but were not yet taken by `tcp_accept`. It used to be a
single slot, and that was a bug the fabric drill found: a second SYN
overwrote the first, orphaning an established connection whose data
nobody would ever read while the client saw every send succeed. The
backlog is a FIFO now; a SYN that arrives with it full is dropped,
and the client's own SYN retransmission retries.

### Sockets as values: the language surface

An mshl host that holds a network view — `mshrun` given `{ tag: net,
netview: net }`, or a shell whose unit gives one — offers the network
as commands whose values are **handles**: a socket or a listener is a
value the program passes around, and the capability it stands for is
released when the last value naming it is gone (the interpreter's
reference counting calls the host's drop, which is `tcp_close`). A
handle nobody binds is closed at the end of the statement that made it.

```
let s = (connect 10.0.2.100 9000)?     # ok <socket 2>, or err "refused"
send $s "hello"                        # ok 5
let reply = (from-bytes (recv $s)?)?   # recv gives bytes; from-bytes checks UTF-8
close $s                               # explicit; dropping $s does the same
let l = (listen 7778)?                 # ok <listener 3>
let c = (connect ::1 7778)?            # loopback: the handshake completes inside the call
let a = (accept-connection $l)?                   # ok <socket 5>
match (recv $a) { ok $b => …; err $e => echo "peer: ${e}" }
status $a                              # established, peer_closed, closed, listening …
```

Every command the network can fail answers a **result** — `ok` with the
socket, the count sent, or the bytes received; `err` with the reason
as a word from the protocol's own enumeration (`refused`, `denied`,
`closed`, `bad`, `no_space`), so a script matches on it (`err closed
=> …`) — and never hangs on a dead peer: `recv` on a socket whose peer
closed with nothing buffered is `err closed`. Each command declares
what it takes and answers (`signature connect`), so a port that is not
an int is refused before the call. Addresses are dotted IPv4 (carried v4-mapped) or IPv6
with one `::`. `send` moves a string or bytes in 512-byte pieces;
`recv` returns up to 32 KB (`recv $s 100` asks for fewer).
Waiting — for the handshake, for data, for room to send, for a
connection to accept — is a doorbell: the host hangs one notification
on every socket it makes (`watch`) and sleeps on it whenever the
service answers `would_block`, so a waiting script costs nothing and
wakes the moment something happens. `connect` and `send` end when the
stack gives up on the peer (an `err`); `accept-connection` and `recv` wait as long
as it takes.

The network drill's third step is such a script (`scripts/net-drill.msh`,
run by `mshrun` from the boot archive with only a network view): it
echoes through the wire, then listens, connects to itself over
loopback, accepts, sends and receives, then pushes 5000 bytes through
the wire echo and through loopback with a recursive `recv-all` (the
window at work: more than one segment in flight each way), then
proves a closed peer and a refused destination are errors as values.

### Datagrams

UDP is the same shape with no connection: `udp-bind PORT` (0 for any
port; a filtered view may bind only that way) makes a `udp` handle,
`udp-send $u ADDR PORT DATA` sends one datagram of up to 1452 bytes
to an address the view allows, and `udp-recv $u` waits for the next
one and answers `{ from, port, data }` — the sender's address as text,
its port, the bytes. A socket keeps eight datagrams behind it; more
are dropped, as datagrams are. Checksums are computed on the way out
and checked on the way in (a v4 sender may leave it out). Loopback
works for both families. The drill binds 5353, sends to it from an
ephemeral socket over `::1` and over `10.0.2.15`, and answers back.
### Names

The stack resolves names itself: `resolve NAME` answers `ok` with a
list of addresses as text (IPv6 first, then IPv4, as the resolver
returned them) or `err nxdomain`, `err timeout`, `err refused`, `err
no_resolver`, `err blocked` (below); `connect`, `udp-send` and `fetch` take a name wherever
they take an address. netsvc asks the resolvers its settings file
names (`conf/net.msh`, `{ resolvers: [::1, 10.0.2.3] }`, given to the
unit as a file from the archive), in order: AAAA and A at once, two
tries of half a second each, the next resolver when one refuses or
never answers, and a cache by the answer's TTL (a minute for a name
that does not exist). A DNS message is `lib/dns.zig` — labels,
compression pointers, EDNS0 with a 1232-byte payload, A and AAAA and
a CNAME chain followed within one answer; host-tested — and nothing
else of the wider world: no search lists, no hosts file, no mDNS, no
DNSSEC, no TCP fallback (a truncated answer is what it is). A
resolver's identity is its address; the answers are trusted as far
as that goes, which is where TLS comes in. Connecting by name tries
each address in turn, a bounded attempt (1.5 s) each while others
remain, so an IPv6 address behind a gateway that cannot route it
costs a moment, not the stack's whole retransmission run.

**Whose resolvers (2026-12-17).** The machine's choice of resolvers
is one setting, the administrator's, made in Settings (Network, "Name
resolution") or with `net-resolver-set`, live and for everyone:

| Choice | Asks | A blocked name comes back |
|---|---|---|
| `dhcp` | the resolvers each interface's lease (or static entry) names | as the network's resolver says |
| `quad9` | Quad9's filtering, DNSSEC-validating service: 9.9.9.9, 149.112.112.112, 2620:fe::fe, 2620:fe::9 | NXDOMAIN |
| `cloudflare-malware` | Cloudflare for Families, malware blocking: 1.1.1.2, 1.0.0.2, 2606:4700:4700::1112, 2606:4700:4700::1002 | 0.0.0.0 |
| `custom` | the addresses given, and only those | as they say |
| `auto` | what a settings file with no `resolver` key has always meant: its `resolvers` list, then the leases' | |

`conf/app/net.msh` keeps it as `resolver: quad9` (and `resolvers: [...]`
for `custom`). Every choice but `auto` is **asked alone**: if Quad9 does
not answer, a name does not resolve (`err timeout`), and nothing asks
the network's resolver in its place — a filter that quietly stood aside
whenever it was slow would be no protection. The log says what is asked
(`netsvc: resolver choice quad9 (set by an administrator): 9.9.9.9 …;
asked alone, no other stands in`). Changing the choice empties the
cache. `net-resolver` answers the choice, the resolvers asked now, the
custom list and the presets on offer (with each one's DNS-over-TLS name,
`dns.quad9.net` and `security.cloudflare-dns.com`, for a `dotd` pointed
at it: netsvc itself sends plain DNS on port 53).

A name a filter refuses is `err blocked`, told apart from `err
nxdomain` when the resolver says so: an extended DNS error (RFC 8914)
of Blocked, Censored, Filtered or Prohibited in the answer's OPT record,
or an answer of only `0.0.0.0` / `::`. Quad9 answers a blocked name with
a plain NXDOMAIN, which no client can tell from a typo; a browser that
gets `nxdomain` with Quad9 chosen can say only that the name "does not
exist, or is blocked by your resolver". The `dnsfilter` drill resolves
a name its name server blocks with an extended error and one it answers
`0.0.0.0` (both `blocked`), one that does not exist (`nxdomain`), then
chooses Quad9 on a network that reaches nothing outside the host and
sees a name the local server would have answered fail with `timeout`.

**dnsd** is the OS's own name server: one zone from `conf/dns.msh`
(`{ zone: moss.test, ttl: 300, names: { www: [::1], node1:
[10.77.0.1, fdcc::1] } }`; an IPv4 address answers A, an IPv6 one
AAAA), served on UDP 53 through its own network view. A name in the
zone it lacks is NXDOMAIN; a name outside the zone is REFUSED, which
sends a resolver that asked it first on to the next server. It is the
resolver's first stop on a node, the fabric's way to a name instead
of `10.77.0.N`, and the gate's hermetic upstream: the network drill
resolves `www.moss.test` and `node1.moss.test` through it, gets
`nxdomain` for a name it does not have, and connects by name over
loopback. A one-off check through slirp's forwarder resolved a public
name to its four addresses and fetched the page by name.

**dotd** closes the gap the cleartext resolver leaves — that a name
query and its answer cross the wire in the open. It is a DNS-over-TLS
forwarder (RFC 7858): it binds UDP 53 on its view, so netsvc's
resolver reaches it as an ordinary local resolver (point `resolvers`
at `::1`), and for each query it opens a TLS 1.3 connection to the
configured upstream, sends the message framed as DNS-over-TCP is (a
two-byte length, then the bytes), reads the reply the same way, and
sends it back. It verifies the upstream's certificate for the
configured name against the trust roots its unit gave, and against the
wall clock; a query fails closed if the time is unknown or no root
vouches. Settings are `conf/dot.msh` (`{ upstream: 1.1.1.1, port: 853,
name: cloudflare-dns.com }`). It never parses the DNS itself — it moves
opaque messages — so it is only the resolver's private path out; the
`dot` drill points netsvc at dotd and resolves a name that only the
upstream (a DoT server built from moss's own TLS server, run by the
runner) answers, so a right address proves the private path end to
end. One query per connection for now; a real resolver keeps it alive.

### Time

The time service (`user/clock.zig`, the `clock` unit) learns the time
over SNTP (RFC 4330, `lib/sntp.zig`, host-tested): it asks each server
its settings file names (`conf/clock.msh`, `{ servers: [::1,
time.cloudflare.com], serve: true, interval: 3600 }`) — names resolve
like any other — four questions apiece, keeps the median offset of the
best half by delay, and sets the kernel's clock with the `clock`
grant; a server more than a day away is not believed, and a node with
no RTC keeps asking every thirty seconds until one answers. It serves
SNTP itself on UDP 123, so a node learns the time from a peer: the
fabric's time comes from the fabric, and the drill's node asks itself
over loopback (the same loop answers questions while its own is out).
`date` in the language is the result: `ok { unix, ms, iso, year …
weekday, source }` or `err no_clock`. A one-off check through slirp
synced from a public server to within the round trip. In the cluster
profile (`clock-cluster`, `conf/clock-cluster.msh`) node 1 serves the
time its RTC gave it and every node asks `10.77.0.1` — node 1 asks
itself — so the fabric agrees on one clock; the fabric-login drill
requires node 2 to have synced from node 1 (the `fabric` drill is the
kernel's own, with no init and no units). Until its first answer a node asks
again every ten seconds (a peer may still be booting), hourly after.

### HTTP: handlers are functions

On top of those sockets, an mshl host with a network view speaks
HTTP/1.1 — the small part a script needs, parsed and formatted in
`lib/http.zig` (host-tested), JSON in `lib/json.zig` beside it:

```
# a server: the handler is a function of the request record
def handler [req] {
  match $req.path {
    "/hello" => "hello from moss"                       # 200 text/plain
    "/items" => (ls data? | select name size)           # 200 application/json
    "/echo"  => { status: 200, headers: { x-method: $req.method }, body: $req.body }
    _        => { status: 404, body: "no such page" }
  }
}
let l = (listen 8080)?
serve $l $handler          # forever; `serve $l $handler 4` returns after four

# the primitives underneath, for anything serve does not do
let s = (accept-connection $l)?
let req = (http-read $s)?  # ok { method, path, query, headers, body } / err
http-write $s { status: 204 }
close $s

# a client
let r = (fetch http://10.0.2.100:9001/hello)?          # ok { status, headers, body }
let p = (fetch http://10.0.2.100:9001/api { method: POST, body: { n: 1 } })?
```

A request record has `method`, `path` (before any `?`), `query` (the
text after it, or null), `headers` (a record, names lowercased) and
`body` (a string if it is UTF-8, bytes otherwise). What a handler
returns decides the response: a record with `status`, `headers` or
`body` is explicit (`body` may be text, bytes, or data); a string is
`200 text/plain`; a list, record or table is `200 application/json`
(`to-json` / `from-json` are the language's own way to and from JSON,
tables included, floats as floats). A handler that fails, or returns
an `err`, answers `500` with the message and the server goes on. Every
response carries `Content-Length`, and a `Date` once the system knows
the time (an origin with a clock must say so). Connections are kept alive as
HTTP/1.1 expects: `serve` answers every request a connection carries
— pipelined ones too, since bytes read past one request wait for the
next — until the peer says `Connection: close`, the count runs out, a
handler's record says `close: true`, or the connection sits idle for
three seconds; `http-write` says keep-alive unless the record says
`close: true`. A chunked request or response body is decoded (the
sizes and any trailers dropped); what is sent is always framed by a
length. Bodies are bounded (a 16 KB head, a 256 KB body, ten seconds
for the rest of a message that began). `fetch` keeps up to four idle
connections by address and port and reuses one for the next request
to the same place; a kept connection the peer closed meanwhile is
noticed by the empty answer and the request goes once more on a fresh
one, and `{ keep: false }` in the options asks for a close instead.
`fetch` takes an `http://` or `https://` URL — parsed by
`lib/web/url.zig`, the WHATWG parser, so a name, an address, an IPv6
literal, userinfo and a fragment are all understood — and its options
record says how far to go. `follow`: redirects, ten by default, `false`
to see the 3xx itself; a 303 or a redirected POST is retried as a GET
without its body, a redirect to another origin drops `Authorization`
and `Cookie`, and the answer's `url` and `redirects` say where it
ended. `decode`: gzip and deflate bodies are asked for and inflated,
the `content-encoding` and `content-length` headers dropped from the
answer; `false` keeps the wire bytes. `to: PATH`: the body streamed
into a file through the host's view as it arrives — only the head is
held in memory, so a download is bounded by the disk and not the
budget; the answer has `bytes` and no `body`, and identity encoding is
asked for. `max`: the body cap, 256 KB in memory unless raised.
`timeout`: milliseconds to wait on the peer, ten seconds by default.
`method: HEAD`: the head alone, its `content-length` describing the
body that never comes. `host`: the certificate's name when it is not
the URL's. The standard library's `web` module is the wget over it:
`let web = (use web)`, then `$web.save URL PATH` (a download with
redirects, answering `{ url, status, bytes, redirects }`), `$web.head
URL`, `$web.text URL`. On the serving side a handler may answer
`body: { file: PATH }` — the file is sent from the view in 32 KB
pieces with a `Content-Type` from its name, never whole in memory;
`repeat: N` sends it N times, a fixture server's large body — and a
HEAD request gets the head of whatever the handler answered.

What comes back can be read as a page, not just text: `html-parse` turns
markup into a tree of records (`{ tag, attrs, children }`, `{ text }`,
`{ comment }`, `{ doctype }` — the DOM as data), `html-select SELECTOR`
answers `ok` with the subtrees a CSS selector matches (Level 3 and the
useful Level 4: `:is`, `:not`, `:has`, `:nth-child`, every attribute
operator) or `err` for a selector it cannot read, and `html-text` is
what the page says without its markup. Each takes the markup or a
parsed tree, as an argument or through the pipe:

```
let page = (fetch https://example.com/)?
let title = (($page.body | html-select "head > title")? | map { $it | html-text })
let links = (($page.body | html-select "a[href]")? | map { $it.attrs.href })
```

`html-style SELECTOR` answers the computed style of the matching
elements as records — `display`, `color`, `font-size`, the margins and
borders, and the rest a layout needs — after the cascade of the page's
own `<style>` sheets over the user agent's; `css-parse` turns a
stylesheet into data (`{ selector, declarations }` rules and at-rules).

The parser is the standard's (`lib/web/html.zig`, host-tested against
the html5lib corpus: every tokenizer and tree-construction case agrees)
and runs in the caller's process — a parser over untrusted bytes,
bounded by the interpreter's arena and the domain's budget; nothing in
these commands executes a page.

`web-render URL` does execute one, the way a browser window will: it
spawns a **page domain** — the `webpage` program from the store, a
child holding exactly one capability, a badged channel back to this
script's `mshrun` — and answers that channel as the page's broker,
fetching what the page opens over the script's own network view and
trust roots. The page reads the bytes, parses, styles and lays them
out in its own arena (20 MB; past it the page dies and the command
says so), and hands back its document, which `web-render` returns as
`{ url, title, dom }` — the `dom` being the tree `html-parse` makes,
so `html-select` and `html-text` read it. A script needs a `spawner`
grant and a budget with room for a 28 MB child. The mechanics — the
protocol in `shared/web.zig`, the host and broker in
`user/webhost.zig` — are the ones the browser's tabs use (see
[The web](web.md)). Beside it, for an app that hosts pages: `save-as
NAME DATA` opens the session's Save dialog and writes through the
grant the user makes there, `page-info ID` reports a page domain's
memory against its budget, and `log TEXT` writes a line to the log at
once (from inside a GUI's `update`, where `echo` waits).

### TLS: the client, and whom it trusts

`tls-connect HOST PORT [{ host: NAME }]` opens a TCP connection and
shakes hands over it — TLS 1.3, the standard library's client wrapped
by `lib/tls.zig` over a transport of the socket's send and receive —
and answers a `tls` handle that `send`, `recv`, `status` and `close`
take exactly like a socket. `fetch https://…` opens one the same way
(port 443 unless the URL says otherwise) and keeps it in the pool like
any other. The server's certificate must be for NAME — the host as
written unless the option says otherwise (a server reached by address,
or a name that is not the certificate's) — and must chain to a root the
program **trusts**: the roots it reads from `assets/tls/roots.pem` in
its filesystem view — reference data seeded from the archive into the
`assets/` tier at first boot and updatable in place (see [the
filesystem page](filesystem.md)). The roots reload when that file's
mtime or size changes, so refreshing the bundle takes effect with no
restart. A program that can read no roots cannot trust anyone:
`tls-connect` answers `err no_roots`, never an unverified connection —
there is no "insecure" switch. The gate seeds its own test root there
(`lib/tls/moss-test-ca.pem`, which also signs the certificate the
runner's server presents); the Mozilla bundle as curl publishes it
rides along at `assets/tls/ca-bundle.pem`.

Two more things a handshake needs are the system's: the wall clock,
to judge a certificate's validity (`err no_clock` before the RTC or
the time service has set it), and entropy for the key share, from the
kernel pool `rngd` seeds (`err no_entropy` before it has). What goes
wrong is a result by its word: `untrusted` (no root vouches for the
chain), `host_mismatch`, `expired`, `alert:<description>` (the server
said why), `closed`, `too_many` (four sessions per program), or the
transport's own reason. A session is four record-sized buffers and the
roots parse into an arena — some 600 KB together, mapped on first use.

```mshl
let t = (fetch https://example.com/)?                       # 200, by the Mozilla roots
let c = (tls-connect tls.moss.test 31910)?                    # a tls handle
send $c "GET / HTTP/1.0\r\n\r\n"
let page = (from-bytes (recv $c)?)?
close $c
match (fetch https://10.0.2.2:31910/) { err host_mismatch => …, … }
```

### TLS: the server

The other side is `tls-listen PORT` — a plain TCP listener that
`accept-connection` and `serve` shake hands over. `accept-connection` on a tls-listener does
the TCP accept and the TLS 1.3 handshake and answers a `tls` connection;
`serve` over one runs the same accept/read/handle/write loop as plain
HTTP, so a handler is an ordinary function of the request record and
the answer goes back encrypted. The server needs an identity its unit
gives it: the certificate chain as `{ tag: cert, file: … }` and the
private key as `{ secret: … }` (staged through a `{ tag: buf, shm: 1 }`
buffer and wiped once read); without both, `tls-listen` answers `err
no_identity`. The server is TLS 1.3 only — one x25519 key share, the
three IANA AEAD suites, an ECDSA P-256 or Ed25519 certificate — written
here on the standard library's crypto, since it ships no TLS server.

```mshl
let l = (tls-listen 8443)?
let c = (accept-connection $l)?                 # a tls connection, handshake done
let req = (http-read $c)?
(http-write $c { status: 200, body: "secure hello" })?
close $c
# or, the whole loop: serve $l $handler [count]
```

### What the drill proves

The `net` check boots the `net` profile under QEMU's user-mode network
with one extra rule: TCP to `10.0.2.100:9000` is answered by a `cat`
process on the host, an echo. Three oneshot units run in order:

1. `echosrv` (unrestricted view) listens on `:7777`, family-agnostic,
   and echoes two connections until each closes.
2. `echocli` (unrestricted view) round-trips through the loopback path
   over a v4-mapped address, then over IPv6 to the same listener; then
   over the wire to the host echo; then proves an IPv6 wire round trip
   by pinging the v6 gateway and watching `ping_check` count the reply.
3. `net-script` (unrestricted view, an mshl script under `mshrun`)
   does the wire echo and a listen/connect/accept loop over loopback
   from the language, moves 5000 bytes each way, `fetch`es a page from
   a canned server the host runs behind `10.0.2.100:9001`, parses a raw
   request with `http-read` and answers it with `http-write` over
   loopback, then **serves four pages to the runner itself** — the
   check connects through a port forward (`127.0.0.1:31909` → `:8080`)
   and asserts a text page, a JSON page, a POST echoed with a custom
   header, and a 404 — then speaks TLS both ways to the host. As a
   client: the runner runs `openssl s_server -www` at
   `127.0.0.1:31910` with the certificate for `tls.moss.test` (which
   `dnsd`'s zone maps to `10.0.2.2`, slirp's name for the host), and
   the script `fetch`es `https://tls.moss.test` by the drill's own
   root, sees `https://10.0.2.2` refused with `host_mismatch`, and
   drives a `tls-connect` handle by hand. As a server: the script
   `tls-listen`s on `:8443`, and the runner connects with `openssl
   s_client` through a port forward (`127.0.0.1:31911`), verifying the
   moss server's certificate against the drill's root and reading the
   page it serves. Finally it checks that a closed peer and a refused
   destination come back as `err` values. The check also writes the
   wire's packets to `zig-out/check/net.pcap`.
4. `boxed` (filtered view: `10.0.2.100:9000` only) reaches the echo,
   and is refused on the v4 gateway, the v6 gateway, loopback, listen,
   ping, and derive.

The fabric check runs `netsvc` in cluster mode on every node with the
QEMU instances joined by a hub, and the `vmnode` check hands a second
NIC through to a moss guest that runs its own `netsvc` as node 2.

## In detail

- **Tables.** Up to 64 sockets and 16 views per service: a socket's
  buffers are committed from the service's own memory the first time
  its slot is used, so the service's budget bounds how many are open at
  once, and one program may hold at most 32 (a refusal is `no_space`,
  and the service's log says which bound it met; the browser waits for
  a socket rather than failing a page's request). A listener's
  backlog holds 8 connections. Each socket has a 1 MB receive buffer
  (its free space, said with window scaling, is the advertised window)
  and a 32 KB send ring (unacknowledged and unsent
  bytes); a `tcp_send` queues at most 32 KB, all or `would_block`, and
  a `tcp_recv` returns at most 32 KB — a whole bulk-transport buffer,
  so a remote home's read-ahead window crosses in one exchange. A view
  attaches an 8-page buffer. The socket table is zero-initialized so
  it lives in `.bss` (a default that is not zero once put 400 KB in the
  image, which the loader stage — then 256 KB — reported as "missing
  from the boot archive"), and the buffers live in arrays beside it:
  a record with 96 KB of buffer in it cannot be reset by a struct
  literal, which builds the whole record on the stack first.
- **Segments.** MSS 1440 announced and accepted (the option is parsed
  from the peer's SYN; 536 without one); a segment is at most that
  plus 20 bytes of header, and the driver's frame is 2048 bytes.
- **Ports.** Listening ports are 1–65535 as asked; connecting sockets
  take ephemeral ports from 40000 upward, wrapping back to 40000.
- **Sequence numbers** start from the low bits of the cycle counter.
  A listener's children inherit its badge, so the accepting view owns
  them.
- **Retransmission.** The scan runs on every drain (interrupt or
  tick): a socket with anything unacknowledged whose timer (`rto`,
  `cycleHz / 5` at first, doubled per retry up to 16×) has expired
  resends its oldest unacknowledged thing — the SYN or SYN+ACK in the
  handshake states, else the first in-flight segment from the send
  ring, else the FIN; the ninth expiry closes the socket. A SYN+ACK
  that gives up leaves a closed child at the head of the backlog,
  which `tcp_accept` discards. A fresh ACK that advances resets the
  count and the timeout.
- **Loopback reentrancy.** On loopback an emit runs the peer, whose
  ACK runs our input, which would send more: `tcpOutput` is guarded
  per socket, so the nested call returns and the outer loop re-reads
  the window it changed.
- **Loopback ordering.** Emitting to a local address runs the peer's
  processing synchronously, inside the send, so all bookkeeping for a
  segment is done before it is emitted — the ACK may have cleared the
  in-flight slot by the time the call returns.
- **The driver.** virtio-net over PCI with MSI-X; 8 receive and 4
  transmit descriptors, 2048-byte frames with a 12-byte virtio header,
  DMA buffers from `dma_alloc` translated through the SMMU. Receive
  buffers are reposted as they drain. The device's config space is read
  at aligned offsets (a lesson).
- **Gateways.** In slirp mode the service resolves both gateways (ARP
  for v4, neighbor solicitation for v6) before it serves its first
  client. In cluster mode the segment has no gateway: its own prefixes
  are on-link and frames go to the broadcast MAC — only its prefixes,
  like any interface (until 2026-09-18 it claimed every destination,
  and the desktop's DNS queries and connects went out the hub as
  broadcasts instead of through the leased NIC beside it); anything
  else routes through an interface with a gateway, the leased one.
- **Resolvers** are asked in order, AAAA and A together, four tries of
  250 ms each before the next; a resolver silent through its tries is
  left alone for thirty seconds and lookups start at the first live one.
  A resolver at one of the stack's own addresses is skipped outright
  while nothing here is bound to UDP 53 (the desktop's stack lists the
  node's name server, which its profile does not run; until 2026-09-24
  the first lookup of every thirty seconds paid a second of silence to
  learn that). Answers are kept per family and ordered with the family the
  stack can route first. A lease warms its gateway's and resolvers'
  MACs as it binds. Every lookup logs one line.
- **The receive window** is the free room in a 64 KB buffer; a read
  that reopens a window under one segment sends a window update, or the
  sender waits for its persist timer.
- **Filtered views** answer `denied` to `tcp_listen`, `ping`, and
  `derive`, and to `tcp_connect` for any destination but their own.
  `derive(::, 0)` from an unrestricted view clones it unrestricted;
  any other address or port makes a filtered view.
- **Errors.** `would_block` (nothing to accept, nothing received, a
  segment still in flight), `denied` (the view forbids it), `refused`,
  `closed` (send on a socket that is not established or in
  `close_wait`; recv with nothing buffered after the peer closed),
  `bad` (unknown socket, wrong view, bad port or length, no buffer),
  `no_space` (no socket or view slot).
- **Doorbells.** One notification per socket; `watch` replaces an
  earlier bell (dropping it) and rings immediately if there is already
  news. The bell is dropped with the socket.
- **A connection is `established` or `close_wait`.** A client polling
  `tcp_status` after `tcp_connect`, and `tcp_accept` looking at the
  head of a backlog, must take both: a peer that answers and closes
  at once (a canned server, a probe) can move the socket through
  `established` into `close_wait` between two polls, and a loop that
  waits for `established` alone then sleeps on a bell that never
  rings again (found 2026-09-04 on the first Linux host, whose faster
  QEMU made the ordering likely).

## Known limits and bugs

- `fetch` decodes gzip and deflate, not br (the brotli decoder wants
  its output size up front); a download cannot be resumed by range; the
  URL parser has no UTS46 mapping table (non-Latin domains are
  punycoded as written, not case-folded) and no setters.
- The stack is small by design: a send window bounded by the peer's
  advertised window and our 32 KB ring, no congestion control, no
  window scaling, no selective acknowledgement, in-order receive (a
  lost segment stalls delivery until it is retransmitted), no
  TIME_WAIT (a closed socket lingers two seconds, and a segment for a
  connection the stack no longer has is answered with a reset, so a
  peer still sending fails at once instead of retransmitting into
  silence); UDP keeps eight datagrams per socket and drops the rest.
  It is the fabric's transport and a script's, not a general-purpose
  host stack.
- Blocking is `would_block` plus a doorbell; the async ring transport
  as a wakeup path for network I/O is planned, not built. The
  language's `accept-connection` and `recv` wait on the doorbell for as long as
  it takes — a server's `accept-connection` with no client never returns — and
  `connect` and `send` until the stack gives up (about 16 s of
  retransmission), then answer `err`.
- The language has no `ping` and no `derive` (a script's view is what
  its manifest gave it); a socket value cannot cross to another program
  (no channel surface yet).
- TLS is TLS 1.3 only, and a spare one: x25519 key share alone (a
  client offering no x25519 share is refused), the three IANA AEAD
  suites, and — on the server — an ECDSA P-256 or Ed25519 certificate
  (no RSA server key). No client certificates, no session resumption,
  no revocation checking (CRL, OCSP); DNS over TLS is dotd forwarding
  one query per connection (no keep-alive, no DoH). The trust roots
  live in the `assets/` tier and reload on change, but the change signal
  is mtime-and-size, so two writes within one second that leave the size
  unchanged are not noticed. A program holds at most four connections (client and server
  share the pool). A `serve` handles one connection at a time — the language has no concurrency, so a
  slow handler, or a kept connection that sits idle (up to three
  seconds), holds the next client at the door (the listener's backlog
  holds eight). What is sent is always framed by a length, never
  chunked; a chunked body over 256 KB is refused.
- A server's `serve` never returns unless given a count; there is no
  way to stop it from inside the script but an error.
- Thirty-two sockets and sixteen views per service are static pools.
- A filtered view allows one destination, IPv4 by way of a unit file
  (`allow:` takes a dotted v4 address); an IPv6 allowlist can be made
  through `derive` directly but not from a unit file.
- Several NICs are driven, but a link's state is not read (virtio-net
  negotiates no STATUS feature): an interface is "up" when it has an
  address. DHCPv4 only: no router advertisements (the v6 side of a
  DHCP interface is static or absent), no DHCPv6, no DHCP option beyond
  mask, router, resolvers, lease and server id; a route is
  on-link-by-prefix or the first gateway of the family — no metrics, no
  per-destination routes.
- Cluster addressing is static (node N is `10.77.0.N` / `fdcc::N`);
  dynamic addressing is a separate concern.
- Severing an IRQ binding must also mask the line, or a level-triggered
  device storms — a lesson recorded in DESIGN, worth knowing before
  touching the driver's teardown.

## Dig deeper

- DESIGN.md — "Networking" (as built, lessons paid for), "Distribution:
  the fabric" (how the fabric uses sockets, doorbells, and the backlog).
- ROADMAP.md — Phase 10, and the fabric entries that mention netsvc.
- Source — `user/net.zig` (driver, stack, views, sockets, the drill
  roles), `user/netcmds.zig` (sockets as values for mshl hosts),
  `user/httpcmds.zig` (`http-read`, `http-write`, `serve`, `fetch`),
  `user/dotd.zig` (the DNS-over-TLS forwarder) and
  `tools/dot-responder.zig` (the gate's DoT server, moss's TLS server
  over stdio); `user/tlscmds.zig` (`tls-connect`, `tls-listen`,
  `accept-connection`, the sessions, the roots and the server identity) and
  `lib/tls.zig` (the
  client and the server over a transport, roots from PEM, host-tested
  with `lib/tls/`'s test root, certificate and key — including our
  client and server shaking hands over a pipe),
  `lib/http.zig` and `lib/json.zig` (the parsers, host-tested),
  `boot/scripts/net-drill.msh` (the script step), `tools/runner.zig`
  (`httpProbe`: the check as an HTTP client), `shared/lib.zig` (`NetReq`, `NetResp`, `NetErr`, `TcpState`,
  addresses), `boot/conf/units/net*.msh`, `user/init.zig` (the
  `netview` give), `user/fabric.zig` (a client that waits on doorbells),
  `tools/runner.zig` (the QEMU network for each check).
