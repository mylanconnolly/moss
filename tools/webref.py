#!/usr/bin/env python3
"""webref: headless Chrome as the reference for moss's web layout.

    tools/webref URL [--size WxH] [--dark] [--click SELECTOR]
                 [--same-fonts] [--no-scripts] [--settle MS] [--tol PX]
                 [--name NAME | --out DIR]

One page, one viewport, two renderers over the same bytes:

  * the page and everything it asks for come from the webshot cache
    (zig-out/webshot-cache, written by `zig build webshot`): Chrome's
    requests are intercepted over the DevTools protocol (Fetch domain)
    and answered from the cache, anything not cached is refused there;
  * both renderers run in a network namespace of their own (`unshare
    --user --net`), which has no interface but a downed loopback, so
    nothing can leave the machine even if a request slipped past the
    interception; Chrome's NetLog is kept and summarised as the proof;
  * moss's side is `zig build webshot` with WEBSHOT_SCRIPTS=1 and
    WEBSHOT_GEOM (every element's box as JSON); Chrome's is
    tools/webref-geom.js evaluated after the page settled (same JSON
    shape, same element paths);
  * the comparison matches elements by path and reports what differs,
    ranked, with the topmost cause of each family of differences and
    the CSS features Chrome says the element uses; and a picture: moss |
    Chrome | the pixels that differ, the top structural causes boxed and
    numbered on both renderings.

URL may be a file:// page (a saved page, a synthetic reduction): both
read it from disk, and what it asks for comes from the cache as above.
--no-scripts compares the markup as served: moss without
WEBSHOT_SCRIPTS, Chrome with script execution disabled (custom
elements stay undefined in both). --out puts the output somewhere
other than zig-out/webref (a private page's renderings kept out of
the tree). --block PATTERN (repeatable) has Chrome refuse matching URLs
before anything else sees them: a host that must not be contacted even
from inside the namespace (a page's beacons can bypass the Fetch
interception; the NetLog summary below shows what still tried).

--same-fonts runs Chrome with a fontconfig that knows only moss's own
faces (IBM Plex Sans, IBM Plex Mono, Droid Sans Fallback, and the
scripts' faces of assets/fonts), so text is
measured in the same faces and what is left is layout. The default run
uses the machine's fonts: the unmodified truth.

Output: zig-out/webref/NAME/ (report.txt, report.json, side.png,
moss.json, chrome.json, moss.ppm, chrome.png, requests.txt,
webshot.log, netlog.json). Needs google-chrome (or $WEBREF_CHROME),
unshare, and Python's PIL for the picture.
"""
import argparse
import base64
import json
import math
import os
import re
import select
import shutil
import subprocess
import sys
import time
from urllib.parse import urldefrag

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHROME_CANDIDATES = [
    os.environ.get("WEBREF_CHROME", ""),
    "/usr/bin/google-chrome-stable",
    "/usr/bin/google-chrome",
    "/usr/bin/chromium",
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
]
NETNS = ["unshare", "--user", "--net", "--map-current-user"]


def user_agent():
    """The engine's User-Agent, as lib/web/agent.zig builds it for the host."""
    import platform
    src = open(os.path.join(ROOT, "lib/web/agent.zig")).read()
    m = re.search(r'user_agent = "([^"]*)" \+\+ @tagName\(builtin\.cpu\.arch\) \+\+ "([^"]*)"', src)
    arch = {"arm64": "aarch64", "amd64": "x86_64"}.get(platform.machine().lower(), platform.machine().lower())
    return m.group(1) + arch + m.group(2)


# ------------------------------------------------------------ the cache

def fnv1a64(s):
    h = 0xcbf29ce484222325
    for b in s.encode():
        h ^= b
        h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
    return h


class Cache:
    """webshot's cache: FNV-1a-64 of the requested URL names
    `KEY.body` and `KEY.meta` (status, content type, effective URL)."""

    def __init__(self, d):
        self.dir = d
        self.by_effective = {}
        for f in os.listdir(d):
            if f.endswith(".meta"):
                meta = self._meta(f[:-5])
                if meta and meta[2]:
                    self.by_effective.setdefault(meta[2], f[:-5])
                    self.by_effective.setdefault(urldefrag(meta[2])[0], f[:-5])

    def _meta(self, key):
        try:
            lines = open(os.path.join(self.dir, key + ".meta"), encoding="utf-8", errors="replace").read().split("\n")
        except OSError:
            return None
        status = int(lines[0]) if lines and lines[0].isdigit() else 0
        return status, lines[1] if len(lines) > 1 else "", lines[2] if len(lines) > 2 else ""

    def lookup(self, url):
        """(status, content type, effective URL, body) or None."""
        for key in ("%016x" % fnv1a64(url), "%016x" % fnv1a64(urldefrag(url)[0]), self.by_effective.get(url)):
            if not key:
                continue
            meta = self._meta(key)
            if meta is None or meta[0] == 0:
                continue
            try:
                body = open(os.path.join(self.dir, key + ".body"), "rb").read()
            except OSError:
                continue
            return meta[0], meta[1], meta[2] or url, body
        return None


# ------------------------------------------------------------ Chrome

class Chrome:
    """Headless Chrome over --remote-debugging-pipe (fds 3 and 4)."""

    def __init__(self, exe, out, args, env):
        r_in, self.w = os.pipe()
        self.r, w_out = os.pipe()
        # Out of the way of 3 and 4, which the child gets them as.
        r_in2, w_out2 = 200, 201
        os.dup2(r_in, r_in2)
        os.dup2(w_out, w_out2)
        os.close(r_in)
        os.close(w_out)

        def pre():
            os.dup2(r_in2, 3)
            os.dup2(w_out2, 4)

        self.log = open(os.path.join(out, "chrome.log"), "w")
        self.proc = subprocess.Popen(NETNS + [exe] + args, pass_fds=(3, 4), preexec_fn=pre, stdout=self.log, stderr=self.log, env=env)
        os.close(r_in2)
        os.close(w_out2)
        self.buf = b""
        self.next_id = 0
        self.replies = {}
        self.handlers = []

    def send(self, method, params=None, session=None):
        self.next_id += 1
        msg = {"id": self.next_id, "method": method, "params": params or {}}
        if session:
            msg["sessionId"] = session
        os.write(self.w, json.dumps(msg).encode() + b"\0")
        return self.next_id

    def pump(self, timeout):
        """Read and dispatch what arrives within `timeout` seconds."""
        end = time.time() + timeout
        while True:
            left = end - time.time()
            if left <= 0:
                return
            rd, _, _ = select.select([self.r], [], [], left)
            if not rd:
                return
            chunk = os.read(self.r, 1 << 20)
            if not chunk:
                raise RuntimeError("chrome went away (see chrome.log)")
            self.buf += chunk
            while b"\0" in self.buf:
                raw, self.buf = self.buf.split(b"\0", 1)
                msg = json.loads(raw)
                if "id" in msg:
                    self.replies[msg["id"]] = msg
                else:
                    for h in self.handlers:
                        h(msg)

    def call(self, method, params=None, session=None, timeout=30):
        i = self.send(method, params, session)
        end = time.time() + timeout
        while i not in self.replies:
            if time.time() > end:
                raise RuntimeError("chrome: no answer to " + method)
            self.pump(0.05)
        msg = self.replies.pop(i)
        if "error" in msg:
            raise RuntimeError("chrome: %s: %s" % (method, msg["error"]))
        return msg.get("result", {})

    def close(self):
        try:
            self.send("Browser.close")
            self.proc.wait(timeout=10)
        except Exception:
            self.proc.kill()


def find_chrome():
    for c in CHROME_CANDIDATES:
        if c and os.path.exists(c):
            return c
    sys.exit("webref: no Chrome found (set WEBREF_CHROME)")


def family_aliases():
    """moss's alias table (lib/web/families.zig, read from the source so
    there is one table): Arial is Arimo, and the rest, as fontconfig's."""
    src = open(os.path.join(ROOT, "lib/web/families.zig")).read()
    pairs = re.findall(r'\.name = "([^"]+)", \.family = \.(\w+)', src)
    return "".join('<alias binding="same"><family>%s</family><accept><family>%s</family></accept></alias>\n'
                   % (n, f.capitalize()) for n, f in pairs if n.lower() != f)


def fontconfig(out):
    """A fontconfig that knows moss's system faces and nothing else."""
    fd = os.path.join(out, "fonts")
    os.makedirs(fd, exist_ok=True)
    # The system faces, and the scripts' faces a page falls back to
    # (lib/script.zig's `Face`, all of assets/fonts/'s TrueType files):
    # Chrome's fallback then lands on the same face moss's does.
    faces = sorted(f for f in os.listdir(os.path.join(ROOT, "assets/fonts")) if f.endswith(".ttf"))
    for f in faces:
        dst = os.path.join(fd, f)
        if not os.path.exists(dst):
            shutil.copy(os.path.join(ROOT, "assets/fonts", f), dst)
    conf = os.path.join(out, "fonts.conf")
    # A fallback lookup (a pattern with a language and no family) finds
    # Arabic in Plex Sans Arabic (Naskh), as moss's does, and for the
    # languages moss sets in Nastaliq (lib/script.zig `nastaliqLang`) in
    # Noto Nastaliq Urdu first. Without these, fontconfig ranked Nastaliq
    # first for every Arabic-script language (2026-12-16).
    fams = lambda first: "".join("<family>%s</family>" % f for f in (first, "Droid Sans Fallback"))
    nastaliq = "".join(
        '<match target="pattern"><test name="lang" compare="contains"><string>%s</string></test>'
        '<edit name="family" mode="append_last"><string>Noto Nastaliq Urdu</string></edit></match>\n' % l
        for l in ("ur", "pnb", "skr", "ks"))
    with open(conf, "w") as fp:
        fp.write('<?xml version="1.0"?>\n<!DOCTYPE fontconfig SYSTEM "fonts.dtd">\n<fontconfig>\n'
                 "<dir>%s</dir>\n<cachedir>%s</cachedir>\n" % (fd, os.path.join(out, "fc-cache")) +
                 "".join("<alias><family>%s</family><prefer>%s</prefer></alias>\n" % (g, fams(f)) for g, f in (
                     ("sans-serif", "IBM Plex Sans"), ("serif", "Tinos"), ("system-ui", "IBM Plex Sans"),
                     ("monospace", "IBM Plex Mono"))) +
                 family_aliases() +
                 '<match target="pattern"><edit name="family" mode="append_last"><string>IBM Plex Sans</string></edit></match>\n' +
                 nastaliq +
                 '<match target="pattern"><edit name="family" mode="append_last"><string>IBM Plex Sans Arabic</string></edit></match>\n'
                 "</fontconfig>\n")
    return conf


def run_chrome(a, out, cache):
    exe = find_chrome()
    profile = os.path.join(ROOT, "zig-out/webref/profile")
    shutil.rmtree(profile, ignore_errors=True)
    netlog = os.path.join(out, "netlog.json")
    w, h = a.size
    args = [
        "--headless=new", "--remote-debugging-pipe", "--user-data-dir=" + profile,
        "--no-first-run", "--no-default-browser-check", "--disable-extensions", "--disable-sync",
        "--disable-background-networking", "--disable-component-update", "--disable-default-apps",
        "--disable-domain-reliability", "--disable-client-side-phishing-detection", "--metrics-recording-only",
        "--disable-features=NetworkTimeServiceQuerying,AutofillServerCommunication,OptimizationHints,MediaRouter,Translate,InterestFeedContentSuggestions",
        "--host-resolver-rules=MAP * ~NOTFOUND", "--proxy-server=http://127.0.0.1:9", "--proxy-bypass-list=<-loopback>",
        "--hide-scrollbars", "--force-device-scale-factor=1", "--window-size=%d,%d" % (w, h),
        "--user-agent=" + user_agent(), "--log-net-log=" + netlog, "--mute-audio", "about:blank",
    ]
    env = dict(os.environ)
    if a.same_fonts:
        env["FONTCONFIG_FILE"] = fontconfig(out)
    c = Chrome(exe, out, args, env)
    requests = []
    state = {"loaded": False}

    def on_event(msg):
        m, p, s = msg.get("method"), msg.get("params", {}), msg.get("sessionId")
        if m == "Fetch.requestPaused":
            url = p["request"]["url"]
            if url.startswith("file:"):
                # A local file is the disk's, never the network's.
                requests.append(("file", p.get("resourceType", ""), url))
                c.send("Fetch.continueRequest", {"requestId": p["requestId"]}, s)
                return
            got = None if url.startswith("data:") else cache.lookup(url)
            if got is None:
                requests.append(("refused", p.get("resourceType", ""), url))
                c.send("Fetch.failRequest", {"requestId": p["requestId"], "errorReason": "BlockedByClient"}, s)
                return
            status, ctype, eff, body = got
            if urldefrag(eff)[0] != urldefrag(url)[0]:
                # The cache followed a redirect: say so, as the server did.
                cache.by_effective.setdefault(eff, None)
                requests.append(("redirect", p.get("resourceType", ""), url + " -> " + eff))
                c.send("Fetch.fulfillRequest", {"requestId": p["requestId"], "responseCode": 302,
                                                "responseHeaders": [{"name": "Location", "value": eff}], "body": ""}, s)
                return
            requests.append(("cache", p.get("resourceType", ""), url))
            hdrs = [{"name": "Content-Type", "value": ctype or "application/octet-stream"},
                    {"name": "Access-Control-Allow-Origin", "value": "*"}]
            c.send("Fetch.fulfillRequest", {"requestId": p["requestId"], "responseCode": status or 200,
                                            "responseHeaders": hdrs, "body": base64.b64encode(body).decode()}, s)
        elif m == "Target.attachedToTarget":
            # A frame or worker of its own: the same interception there.
            sid = p["sessionId"]
            c.send("Fetch.enable", {"patterns": [{"urlPattern": "*"}]}, sid)
            if a.block:
                c.send("Network.enable", {}, sid)
                c.send("Network.setBlockedURLs", {"urls": a.block}, sid)
            c.send("Runtime.runIfWaitingForDebugger", {}, sid)
        elif m == "Page.loadEventFired":
            state["loaded"] = True

    c.handlers.append(on_event)
    try:
        tid = c.call("Target.createTarget", {"url": "about:blank"})["targetId"]
        sid = c.call("Target.attachToTarget", {"targetId": tid, "flatten": True})["sessionId"]
        c.call("Fetch.enable", {"patterns": [{"urlPattern": "*"}]}, sid)
        c.call("Target.setAutoAttach", {"autoAttach": True, "waitForDebuggerOnStart": True, "flatten": True}, sid)
        c.call("Page.enable", {}, sid)
        if a.block:
            # Refused in the renderer, before any interception: a beacon
            # (`sendBeacon`, a keepalive fetch) is not always paused by
            # the Fetch domain, and reached the socket pool (where the
            # namespace stopped it) until these were blocked here.
            c.call("Network.enable", {}, sid)
            c.call("Network.setBlockedURLs", {"urls": a.block}, sid)
        c.call("Emulation.setDeviceMetricsOverride", {"width": w, "height": h, "deviceScaleFactor": 1, "mobile": False}, sid)
        c.call("Emulation.setEmulatedMedia", {"features": [{"name": "prefers-color-scheme", "value": "dark" if a.dark else "light"}]}, sid)
        c.call("Network.setUserAgentOverride", {"userAgent": user_agent()}, sid)
        if a.no_scripts:
            c.call("Emulation.setScriptExecutionDisabled", {"value": True}, sid)
        c.call("Page.navigate", {"url": a.url}, sid)
        end = time.time() + 30
        while not state["loaded"] and time.time() < end:
            c.pump(0.1)
        c.pump(a.settle / 1000)
        for _ in range(a.clicks if a.click else 0):
            r = c.call("Runtime.evaluate", {"expression": "(()=>{const e=document.querySelector(%s); if(!e) return null; e.scrollIntoView({block:'nearest'}); const r=e.getBoundingClientRect(); return [r.left+r.width/2, r.top+r.height/2];})()" % json.dumps(a.click), "returnByValue": True}, sid)["result"].get("value")
            if r is None:
                print("webref: chrome: nothing matches " + a.click)
                break
            for t in ("mouseMoved", "mousePressed", "mouseReleased"):
                c.call("Input.dispatchMouseEvent", {"type": t, "x": r[0], "y": r[1], "button": "left", "clickCount": 1}, sid)
            c.pump(a.settle / 1000)
        if a.click:
            # The pointer off the page, as moss's click leaves no hover.
            c.call("Input.dispatchMouseEvent", {"type": "mouseMoved", "x": 0, "y": 0}, sid)
            c.call("Runtime.evaluate", {"expression": "window.scrollTo(0,0)"}, sid)
            c.pump(0.2)
        geom_js = open(os.path.join(ROOT, "tools/webref-geom.js")).read()
        res = c.call("Runtime.evaluate", {"expression": geom_js, "returnByValue": True}, sid, timeout=120)
        if "exceptionDetails" in res:
            raise RuntimeError("geometry script: " + json.dumps(res["exceptionDetails"])[:400])
        geom = json.loads(res["result"]["value"])
        dh = min(max(int(math.ceil(geom["doc"][1])), h), a.max_h)
        shot = c.call("Page.captureScreenshot", {"format": "png", "captureBeyondViewport": True,
                                                 "clip": {"x": 0, "y": 0, "width": w, "height": dh, "scale": 1}}, sid, timeout=120)
        open(os.path.join(out, "chrome.png"), "wb").write(base64.b64decode(shot["data"]))
    finally:
        c.close()
    json.dump(geom, open(os.path.join(out, "chrome.json"), "w"))
    with open(os.path.join(out, "requests.txt"), "w") as fp:
        for r in requests:
            fp.write("%-8s %-12s %s\n" % r)
    return geom, requests, netlog


def netlog_summary(path):
    """What reached Chrome's network stack, from its NetLog."""
    try:
        txt = open(path).read()
    except OSError:
        return "no NetLog written"
    txt = txt.rstrip().rstrip(",")
    if not txt.endswith("}"):
        txt += "]}"
    try:
        nl = json.loads(txt)
    except ValueError:
        # A log Chrome did not close: the events up to the last whole one.
        cut = txt.rfind("},\n")
        nl = json.loads(txt[:cut + 1] + "]}")
    types = {v: k for k, v in nl["constants"]["logEventTypes"].items()}
    hosts = set()
    tried = ok = 0
    connect_kinds = ("TCP_CONNECT", "UDP_CONNECT", "SOCKET_CONNECT", "TCP_CONNECT_JOB_CONNECT", "SSL_CONNECT_JOB_CONNECT",
                     "HTTP_PROXY_CONNECT_JOB_CONNECT", "SOCKS_CONNECT_JOB_CONNECT", "TRANSPORT_CONNECT_JOB_CONNECT")
    for ev in nl.get("events", []):
        t = types.get(ev.get("type"), "?")
        p = ev.get("params") or {}
        if t == "URL_REQUEST_START_JOB" and "url" in p:
            hosts.add(re.sub(r"^(\w+://[^/]*).*", r"\1", p["url"]))
        # An END (phase 2) of a connect, or a SOCKET_CONNECT's one event.
        if t in connect_kinds and (ev.get("phase") == 2 or t == "SOCKET_CONNECT"):
            tried += 1
            if p.get("net_error", 0) == 0:
                ok += 1
    return ("NetLog: requests that reached Chrome's network stack (its own background ones, and the page's "
            "the interception refused): %s; %d connect attempts, %d succeeded" % (", ".join(sorted(hosts)) or "none", tried, ok))


# ------------------------------------------------------------ moss

def run_moss(a, out):
    w, h = a.size
    env = dict(os.environ)
    env.update({"WEBSHOT_SCRIPTS": "1", "WEBSHOT_VH": str(h), "WEBSHOT_GEOM": os.path.join(out, "moss.json")})
    if a.no_scripts:
        env.pop("WEBSHOT_SCRIPTS")
    # Cache only: no host is allowed a fetch (the namespace has no
    # network either; this keeps webshot from even trying).
    env["WEBSHOT_ALLOW_HOSTS"] = "cache.only.invalid"
    if a.dark:
        env["WEBSHOT_DARK"] = "1"
    else:
        env.pop("WEBSHOT_DARK", None)
    if a.click:
        if a.click.startswith("#") and re.fullmatch(r"#[\w-]+", a.click):
            env["WEBSHOT_CLICK"] = a.click
            env["WEBSHOT_CLICKS"] = str(a.clicks)
        else:
            print("webref: moss clicks only an #id; no click on the engine's side")
    env["WEBSHOT_CACHE"] = os.path.abspath(a.cache)
    cmd = NETNS + ["zig", "build", "webshot", "--", a.url, os.path.join(out, "moss.ppm"), str(w), str(a.max_h)]
    with open(os.path.join(out, "webshot.log"), "w") as log:
        r = subprocess.run(cmd, cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT)
    if r.returncode != 0:
        sys.exit("webref: webshot failed (see %s)" % os.path.join(out, "webshot.log"))
    logtxt = open(os.path.join(out, "webshot.log"), errors="replace").read()
    refused = re.findall(r"webshot: (?:fetch failed|not fetched \(host not allowed, cache only\)): (\S+)", logtxt)
    clicked = re.findall(r"webshot: click at .*", logtxt)
    return json.load(open(os.path.join(out, "moss.json"))), refused, clicked


# ------------------------------------------------------------ comparison

NOTABLE = ("::before", "::after", "filter", "backdrop-filter", "multicol", "sticky", "transform", "float", "clear",
           "writing-mode", "rtl", "overflow-wrap", "hyphens", "text-overflow", "aspect-ratio", "contain", "grid",
           "table", "line-clamp", "flex")


def lines_of(tops, fs):
    """Distinct line rows among a text's fragment tops."""
    rows = []
    for t in sorted(tops):
        if not rows or t - rows[-1] > max(2.0, 0.5 * fs):
            rows.append(t)
    return len(rows)


def label(e):
    s = e["tag"]
    if e.get("id"):
        s += "#" + e["id"]
    elif e.get("cls"):
        s += "." + ".".join(e["cls"].split()[:2])
    return s


def transforms(M, C):
    """Elements whose computed transform differs (rotation by more than a
    degree, scale by more than 1%, translation by more than 1 px)."""
    ident = [1, 0, 0, 1, 0, 0]
    out = []
    for p, c in C.items():
        m = M.get(p)
        if m is None or (not c.get("tf") and not m.get("tf")):
            continue
        a, b = m.get("tf") or ident, c.get("tf") or ident
        rot = lambda t: math.degrees(math.atan2(t[1], t[0]))
        sc = lambda t: math.hypot(t[0], t[1])
        dr = (rot(a) - rot(b) + 180) % 360 - 180
        if abs(dr) > 1 or abs(sc(a) - sc(b)) > 0.01 or abs(a[4] - b[4]) > 1 or abs(a[5] - b[5]) > 1:
            out.append({"path": p, "label": label(c), "moss": [round(v, 3) for v in a], "chrome": [round(v, 3) for v in b],
                        "rotate": [round(rot(a), 1), round(rot(b), 1)], "rect": [m.get("rect"), c.get("rect")]})
    return out


def compare(moss, chrome, tol):
    """Match elements by path and find the causes of what differs.

    Differences propagate, so each is charged to the element whose own
    place or size is wrong, not to everything it moved:
      * horizontally top-down: a box of another width explains the x
        and width of everything inside it (and the heights there, which
        follow from where text wrapped);
      * vertically bottom-up: a box taller because a child is taller is
        that child's doing, and a box lower because an earlier sibling
        is taller is that sibling's; what is left is a height that
        differs while every child agrees, or a place that differs while
        every earlier sibling agrees;
      * siblings that differ the same way are their parent's layout
        (columns, flex, floats): one entry at the parent;
      * `display: inline` boxes are compared across only (Chrome's
        rect for an inline is its font's line box, moss's covers its
        content), and `br` not at all.
    A cause is "text" when fonts explain it: a shrink-to-fit box whose
    width is its text's, an inline placed after text, a block whose
    lines wrapped differently or whose lines are a face's other height.
    """
    M = {e["path"]: e for e in moss["elements"]}
    C = {e["path"]: e for e in chrome["elements"]}
    order = [e["path"] for e in chrome["elements"]] + [p for p in M if p not in C]
    E = lambda p: C.get(p) or M.get(p) or {}
    kids = {}
    for p in order:
        kids.setdefault(E(p).get("parent"), []).append(p)
    is_inline = lambda p: C.get(p, {}).get("display") == "inline" and C[p]["position"] not in ("absolute", "fixed")

    d = {}  # path -> (dx, dy, dw, dh)
    for p in order:
        m, c = M.get(p), C.get(p)
        if m and c and m.get("rect") and c.get("rect") and c["tag"] != "br":
            d[p] = tuple(mm - cc for mm, cc in zip(m["rect"], c["rect"]))

    def vparent(p):
        """The nearest ancestor that is not an inline (for y)."""
        q = E(p).get("parent")
        while q and is_inline(q):
            q = E(q).get("parent")
        return q

    def rel(p):
        dx, dy, _, _ = d[p]
        par, vp = E(p).get("parent"), vparent(p)
        rx = dx - d[par][0] if par in d else dx
        ry = dy - d[vp][1] if vp in d else dy
        return rx, ry

    def vdiff(p):
        """(rel dy, dh) as the vertical comparison sees them."""
        if is_inline(p):
            return 0.0, 0.0
        return rel(p)[1], d[p][3]

    def texty(p, depth=0):
        if E(p).get("text"):
            return True
        return depth < 6 and any(texty(k, depth + 1) for k in kids.get(p, []))

    def tops(side, p, depth=0):
        """The line tops of p's text and of its inline descendants'."""
        e = side.get(p) or {}
        t = list(e.get("tops", []))
        if depth < 8:
            for k in kids.get(p, []):
                if is_inline(k):
                    t += tops(side, k, depth + 1)
        return t

    def boxed(side, p):
        e = side.get(p)
        return e is not None and e.get("rect") is not None

    causes = []
    explained = {}

    # Horizontal: a parent of another width explains its children.
    hroot = {}
    for p in order:
        if p not in d:
            continue
        rx, _ = rel(p)
        if not (abs(rx) > tol or abs(d[p][2]) > tol):
            continue
        par = E(p).get("parent")
        if par in d and abs(d[par][2]) > tol and par in hroot:
            hroot[p] = hroot[par]
            explained[hroot[p]] = explained.get(hroot[p], 0) + 1
        else:
            hroot[p] = p
            causes.append(("h", p))
    # Vertical.
    for p in order:
        if p not in d or is_inline(p):
            continue
        ry, dh = vdiff(p)
        # Children, through inlines, as the vertical comparison sees them.
        ks, stack = [], list(kids.get(p, []))
        while stack:
            k = stack.pop()
            if is_inline(k):
                stack += kids.get(k, [])
            else:
                ks.append(k)
        if abs(dh) > tol and not any(k in d and (abs(vdiff(k)[0]) > tol or abs(vdiff(k)[1]) > tol) for k in ks):
            missing = [k for k in ks if k not in d and (boxed(C, k) or boxed(M, k)) and E(k).get("tag") != "br"]
            causes.append(("vm" if missing else "vh", p))
        if abs(ry) > tol:
            par = E(p).get("parent")
            sibs = kids.get(par, [])
            earlier = sibs[:sibs.index(p)]
            pushed = any((s in d and abs(vdiff(s)[1]) > tol and C[s]["position"] not in ("absolute", "fixed")) or
                         (s not in d and (boxed(C, s) != boxed(M, s))) for s in earlier)
            if not pushed:
                causes.append(("vo", p))

    # Present in one and not the other (an empty inline, which Chrome
    # gives a zero-area rect and moss no fragment, counted apart).
    absent = []
    empty_inlines = 0
    for p in order:
        m, c = M.get(p), C.get(p)
        kind = None
        if m is None:
            kind = "only in Chrome's DOM"
        elif c is None:
            kind = "only in moss's DOM"
        elif c.get("rect") and not m.get("rect"):
            if c["rect"][2] * c["rect"][3] == 0 and c["display"] == "inline":
                empty_inlines += 1
                continue
            kind = "box in Chrome only"
        elif m.get("rect") and not c.get("rect"):
            kind = "box in moss only"
        if kind is None:
            continue
        anc = [x for x in absent if x[0] == kind and (p.startswith(x[1] + ">") or E(p).get("parent") == x[1])]
        if anc:
            anc[0][2] += 1
            continue
        absent.append([kind, p, 0])

    out = []
    for kind, p in causes:
        m, c = M[p], C[p]
        dx, dy, dw, dh = d[p]
        rx, ry = rel(p)
        mag = {"h": max(abs(rx), abs(dw)), "vh": abs(dh), "vm": abs(dh), "vo": abs(ry)}[kind]
        fs = c.get("fs") or 16
        ml, cl = lines_of(tops(M, p), fs), lines_of(tops(C, p), fs)
        par = C.get(c.get("parent") or "", {})
        shrink = c["display"].startswith("inline") or "float" in c.get("feat", []) or c["position"] in ("absolute", "fixed") \
            or "flex" in par.get("display", "") or "grid" in par.get("display", "")
        small = mag <= max(0.35 * max(m["rect"][2], c["rect"][2]), 3 * fs)
        why = "structural"
        if kind == "h" and is_inline(p):
            why = "text"  # an inline goes where the text before it ends
        elif kind == "h" and texty(p) and shrink and small:
            why = "text"  # a shrink-to-fit box: its width is its text's
        elif kind == "vh" and texty(p):
            if ml != cl and ml and cl and abs(dw) <= tol:
                why = "text"  # wrapped into another number of lines
            elif ml == cl and ml > 0 and abs(dh) <= ml * 0.45 * fs + tol:
                why = "text"  # the same lines, a face's other height
        feats = [f for f in c.get("feat", []) if f in NOTABLE or f.startswith("vertical-align")]
        kidfeat = {}
        for k in kids.get(p, []):
            for f in (C.get(k) or {}).get("feat", []):
                if f in NOTABLE:
                    kidfeat[f] = kidfeat.get(f, 0) + 1
        out.append({
            "kind": kind, "why": why, "path": p, "label": label(c), "mag": round(mag, 1),
            "explains": explained.get(p, 0) if kind == "h" else 0,
            "moss": m["rect"], "chrome": c["rect"], "d": [round(x, 1) for x in (dx, dy, dw, dh)],
            "rel": [round(rx, 1), round(ry, 1)], "lines": [ml, cl] if (ml or cl) else None,
            "display": [m.get("display"), c["display"]], "position": [m.get("position"), c["position"]],
            "fs": [m.get("fs"), c.get("fs")], "feat": feats, "kidfeat": kidfeat, "text": (c.get("text") or "")[:40],
            "depth": p.count(">"),
        })

    # A height that differs inside a box of another width is that
    # width's doing (the text wrapped differently): folded into it.
    hcause = {x["path"]: x for x in out if x["kind"] == "h"}

    def width_owner(p):
        q = p
        while q:
            if q in d and abs(d[q][2]) > tol and q in hroot and hroot[q] in hcause:
                return hcause[hroot[q]]
            q = E(q).get("parent")
        return None

    kept = []
    for x in out:
        if x["kind"] != "h":
            o = width_owner(x["path"])
            if o is not None and o is not x:
                o["explains"] += 1
                continue
        kept.append(x)
    # Siblings that differ the same way are their parent's layout (its
    # columns, its flex or grid, its float placement): one entry there.
    groups = {}
    for x in kept:
        groups.setdefault((C[x["path"]].get("parent"), x["kind"], x["why"]), []).append(x)
    out = []
    for (par, kind, why), xs in groups.items():
        if len(xs) < 3 or par not in C:
            out.extend(xs)
            continue
        pc = C[par]
        best = max(xs, key=lambda x: x["mag"])
        g = dict(best)
        g.update({"path": par, "label": "%d children of %s" % (len(xs), label(pc)), "explains": sum(x["explains"] for x in xs) + len(xs),
                  "feat": sorted(set(f for f in pc.get("feat", []) if f in NOTABLE or f.startswith("vertical-align"))),
                  "display": [(M.get(par) or {}).get("display"), pc["display"]], "position": [(M.get(par) or {}).get("position"), pc["position"]],
                  "group": len(xs), "text": "", "lines": None, "depth": par.count(">"), "first": best["path"]})
        if par in d:  # the parent's own boxes, for the picture
            g.update({"moss": M[par]["rect"], "chrome": pc["rect"], "d": [round(v, 1) for v in d[par]]})
        kf = {}
        for x in xs:
            for f in x["feat"]:
                kf[f] = kf.get(f, 0) + 1
        g["kidfeat"] = kf
        out.append(g)
    out.sort(key=lambda x: -(x["mag"] * (1 + math.log1p(x["explains"])) * (1 + 1 / (1 + x["depth"]))))

    # Text sitting lower or higher in its own box, everywhere.
    offs = []
    for p in d:
        m, c = M[p], C[p]
        if m.get("tops") and c.get("tops") and abs(d[p][3]) <= tol and not is_inline(p):
            offs.append((min(m["tops"]) - m["rect"][1]) - (min(c["tops"]) - c["rect"][1]))
    offs.sort()
    text_offset = (offs[len(offs) // 2], len(offs)) if offs else None

    # Features: how many elements with each are causes or absent.
    featstat = {}
    cause_paths = set()
    for x in out:
        if x["why"] == "structural":
            cause_paths.add(x["path"])
            if x.get("group"):
                cause_paths |= {k for k in kids.get(x["path"], [])}
    cause_paths |= {x[1] for x in absent}
    for c in chrome["elements"]:
        for f in c.get("feat", []):
            if f in NOTABLE:
                s = featstat.setdefault(f, [0, 0])
                s[0] += 1
                if c["path"] in cause_paths:
                    s[1] += 1
    return {
        "doc": [moss["doc"], chrome["doc"]],
        "elements": [len(M), len(C)], "matched_with_boxes": len(d),
        "differ": sum(1 for p in d if max(abs(rel(p)[0]), abs(vdiff(p)[0]), abs(d[p][2]), abs(vdiff(p)[1])) > tol),
        "causes": out, "absent": [{"kind": k, "path": p, "label": label(E(p)), "more": n,
                                   "display": [(M.get(p) or {}).get("display"), (C.get(p) or {}).get("display")],
                                   "feat": [f for f in (C.get(p) or {}).get("feat", []) if f in NOTABLE]} for k, p, n in absent],
        "empty_inlines": empty_inlines, "text_offset": text_offset, "featstat": featstat,
        "transforms": transforms(M, C),
    }


KIND = {"h": "horizontal (x/width; children follow)", "vh": "height, children agree", "vm": "height, a child is missing a box",
        "vo": "vertical place, earlier siblings agree"}


def fmt_rect(r):
    return "%g,%g %gx%g" % tuple(round(v) for v in r)


def report(res, a, refused_c, refused_m, clicked, netlog, out_txt, top):
    L = []
    w, h = a.size
    L.append("webref %s at %dx%d%s%s%s%s" % (a.url, w, h, " dark" if a.dark else "", (" click " + a.click + (" x%d" % a.clicks if a.clicks > 1 else "")) if a.click else "", " same-fonts" if a.same_fonts else "", " no-scripts" if a.no_scripts else ""))
    L.append("document: moss %gx%g, Chrome %gx%g" % tuple(round(v) for v in res["doc"][0] + res["doc"][1]))
    L.append("elements: moss %d, Chrome %d; %d matched with a box in both, %d differ in size or in place within their parent by more than %g px" % (
        res["elements"][0], res["elements"][1], res["matched_with_boxes"], res["differ"], a.tol))
    if res["text_offset"]:
        L.append("text within its box: moss's first line sits %+.1f px from Chrome's (median of %d elements)" % res["text_offset"])
    for c in clicked:
        L.append("moss: " + c[len("webshot: "):])
    for why in ("structural", "text"):
        cs = [c for c in res["causes"] if c["why"] == why]
        L.append("")
        L.append("%s differences: %d causes%s" % (why.upper(), len(cs), "" if why == "structural" else " (fonts: widths of words, heights of lines)"))
        for i, c in enumerate(cs[:top if why == "structural" else top // 2]):
            extra = []
            if c["explains"]:
                extra.append("explains %d below" % c["explains"])
            if c["lines"]:
                extra.append("lines %d/%d" % tuple(c["lines"]))
            if c["display"][0] != c["display"][1]:
                extra.append("display %s/%s" % tuple(c["display"]))
            if c["position"][0] != c["position"][1]:
                extra.append("position %s/%s" % tuple(c["position"]))
            if c["fs"][0] and c["fs"][1] and abs(c["fs"][0] - c["fs"][1]) > 0.1:
                extra.append("font-size %g/%g" % tuple(c["fs"]))
            if c["feat"]:
                extra.append("Chrome: " + " ".join(c["feat"]))
            if c.get("group"):
                extra.append("largest: " + c["first"][len(c["path"]):][-60:])
            if c["kidfeat"]:
                extra.append("children: " + " ".join("%s×%d" % kv for kv in sorted(c["kidfeat"].items())))
            L.append("%3d. %-5s %s  [%s]" % (i + 1, "%g" % c["mag"], c["label"], KIND[c["kind"]]))
            L.append("       moss %s | Chrome %s | d %s rel %s%s" % (fmt_rect(c["moss"]), fmt_rect(c["chrome"]), c["d"], c["rel"], ("  \"" + c["text"] + "\"") if c["text"] else ""))
            L.append("       " + c["path"][-110:])
            if extra:
                L.append("       " + "; ".join(extra))
    L.append("")
    tfs = res.get("transforms", [])
    L.append("TRANSFORMS that differ: %d" % len(tfs))
    for t in tfs[:top]:
        L.append("  %s: moss rotate %g° matrix %s at %s | Chrome rotate %g° matrix %s at %s" % (
            t["label"], t["rotate"][0], t["moss"], fmt_rect(t["rect"][0]) if t["rect"][0] else "-", t["rotate"][1], t["chrome"],
            fmt_rect(t["rect"][1]) if t["rect"][1] else "-"))
        L.append("       " + t["path"][-110:])
    L.append("")
    L.append("ABSENT: %d groups%s" % (len(res["absent"]), (" (and %d empty inlines: a zero-area rect in Chrome, no fragment in moss; not counted)" % res["empty_inlines"]) if res.get("empty_inlines") else ""))
    for x in res["absent"][:top]:
        L.append("  %-22s %s%s  display %s/%s%s" % (x["kind"], x["label"], (" (+%d below)" % x["more"]) if x["more"] else "",
                                                     x["display"][0], x["display"][1], ("  Chrome: " + " ".join(x["feat"])) if x["feat"] else ""))
        L.append("       " + x["path"][-110:])
    L.append("")
    L.append("CSS features (Chrome's computed style) on elements that are a structural cause or absent / all with it:")
    L.append("  " + ", ".join("%s %d/%d" % (f, s[1], s[0]) for f, s in sorted(res["featstat"].items(), key=lambda kv: -kv[1][1])))
    L.append("")
    L.append("requests: Chrome %d answered from the cache, %d refused (not cached)%s" % (refused_c[0], len(refused_c[1]), (": " + ", ".join(u[:100] for u in refused_c[1][:8])) if refused_c[1] else ""))
    L.append("          moss %d refused (not cached)%s" % (len(refused_m), (": " + ", ".join(u[:100] for u in refused_m[:8])) if refused_m else ""))
    L.append(netlog)
    txt = "\n".join(L) + "\n"
    open(out_txt, "w").write(txt)
    return txt


def picture(out, res, top):
    try:
        from PIL import Image, ImageChops, ImageDraw
    except ImportError:
        print("webref: no PIL, no picture")
        return None
    mo = Image.open(os.path.join(out, "moss.ppm")).convert("RGB")
    ch = Image.open(os.path.join(out, "chrome.png")).convert("RGB")
    w = max(mo.width, ch.width)
    h = max(mo.height, ch.height)
    pad = lambda im: im if im.size == (w, h) else (lambda c: (c.paste(im, (0, 0)), c)[1])(Image.new("RGB", (w, h), (128, 128, 128)))
    mo, ch = pad(mo), pad(ch)
    diff = ImageChops.difference(mo, ch).convert("L").point(lambda v: 255 if v > 24 else 0)
    base = ch.convert("L").point(lambda v: v // 3 + 40).convert("RGB")
    red = Image.new("RGB", (w, h), (230, 30, 30))
    dpanel = Image.composite(red, base, diff)
    side = Image.new("RGB", (w * 3 + 16, h), (60, 60, 60))
    side.paste(mo, (0, 0))
    side.paste(ch, (w + 8, 0))
    side.paste(dpanel, (2 * w + 16, 0))
    dr = ImageDraw.Draw(side)
    n = 0
    for c in res["causes"]:
        if c["why"] != "structural":
            continue
        n += 1
        if n > top:
            break
        for off, r, col in ((0, c["moss"], (255, 0, 160)), (w + 8, c["chrome"], (0, 120, 255))):
            x, y, rw, rh = r
            dr.rectangle([off + x, y, off + x + max(rw, 1), y + max(rh, 1)], outline=col, width=2)
            dr.rectangle([off + x, y, off + x + 22, y + 13], fill=col)
            dr.text((off + x + 3, y + 1), str(n), fill=(255, 255, 255))
    path = os.path.join(out, "side.png")
    side.save(path)
    return path


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("url")
    ap.add_argument("--size", default="1280x800", help="viewport WxH (1280x800)")
    ap.add_argument("--dark", action="store_true", help="prefers-color-scheme: dark in both")
    ap.add_argument("--click", help="click this element's centre once the page settles (moss: #id only)")
    ap.add_argument("--clicks", type=int, default=1, help="click it this many times, settling after each (1)")
    ap.add_argument("--same-fonts", action="store_true", help="Chrome sees only moss's faces")
    ap.add_argument("--no-scripts", action="store_true", help="scripts off in both: the served markup's layout")
    ap.add_argument("--out", help="output directory (default zig-out/webref/NAME)")
    ap.add_argument("--block", action="append", default=[], metavar="PATTERN",
                    help="URL pattern Chrome refuses outright, before the cache is asked (repeatable; * wildcards)")
    ap.add_argument("--settle", type=int, default=3000, help="ms to let timers run, after load and after the click")
    ap.add_argument("--tol", type=float, default=2.0, help="px a rect may differ by (2)")
    ap.add_argument("--top", type=int, default=25, help="causes listed (25)")
    ap.add_argument("--max-h", type=int, default=6000, help="tallest rendering kept (6000)")
    ap.add_argument("--name", help="output directory name under zig-out/webref")
    ap.add_argument("--cache", default=os.path.join(ROOT, "zig-out/webshot-cache"))
    ap.add_argument("--compare-only", action="store_true", help="redo the comparison from the last run's JSON")
    a = ap.parse_args()
    a.size = tuple(int(v) for v in a.size.lower().split("x"))
    name = a.name or re.sub(r"[^\w.-]+", "_", a.url.split("://")[-1]).strip("_")[:60] + "-%dx%d" % a.size + ("-dark" if a.dark else "") + (("-click" + (str(a.clicks) if a.clicks > 1 else "")) if a.click else "") + ("-samefonts" if a.same_fonts else "") + ("-noscripts" if a.no_scripts else "")
    out = os.path.abspath(a.out) if a.out else os.path.join(ROOT, "zig-out/webref", name)
    os.makedirs(out, exist_ok=True)
    if not os.path.isdir(a.cache):
        sys.exit("webref: no cache at %s (render the page once with `zig build webshot`)" % a.cache)
    cache = Cache(a.cache)
    if not a.url.startswith("file:") and cache.lookup(a.url) is None:
        sys.exit("webref: %s is not in the cache; webref never fetches" % a.url)
    if a.compare_only:
        moss, chrome = json.load(open(os.path.join(out, "moss.json"))), json.load(open(os.path.join(out, "chrome.json")))
        reqs = [l.split(None, 2) for l in open(os.path.join(out, "requests.txt"))]
        requests = [(r[0], r[1] if len(r) > 2 else "", r[-1].strip()) for r in reqs]
        logtxt = open(os.path.join(out, "webshot.log"), errors="replace").read()
        refused_m = re.findall(r"webshot: fetch failed: (\S+)", logtxt)
        clicked = re.findall(r"webshot: click at .*", logtxt)
        netlog = netlog_summary(os.path.join(out, "netlog.json"))
    else:
        moss, refused_m, clicked = run_moss(a, out)
        chrome, requests, nlpath = run_chrome(a, out, cache)
        netlog = netlog_summary(nlpath)
    res = compare(moss, chrome, a.tol)
    json.dump(res, open(os.path.join(out, "report.json"), "w"), indent=1)
    served = sum(1 for r in requests if r[0] in ("cache", "redirect"))
    refused_c = [r[2] for r in requests if r[0] == "refused"]
    txt = report(res, a, (served, refused_c), refused_m, clicked, netlog, os.path.join(out, "report.txt"), a.top)
    pic = picture(out, res, 15)
    sys.stdout.write(txt)
    print("\nwebref: %s%s" % (os.path.join(out, "report.txt"), (" and " + pic) if pic else ""))


if __name__ == "__main__":
    main()
