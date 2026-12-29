#!/usr/bin/env python3
"""Seeded slow server (unit 937). Stdlib only.

    /page?seed=N          a generated page, sent in random pieces with
                          random pauses; every byte of randomness comes
                          from the seed, so a seed runs again identically
    /frame?seed=N         a small framed page, also in pieces
    /res?seed=N&k=KIND    a sub-resource (css, css-import, js, async,
                          defer, module, img, fetch, api) with pauses of
                          its own; some answer 404, some are cut off
                          in the middle

Piece sizes run from 1 byte (forced in the middle of a tag, an
attribute, a UTF-8 character, </script and a comment) to 100 KB,
pauses 0..400 ms, and a page never takes more than 6 s to send.
Chunked framing is HTTP/1.1 with Connection: close, as in httpd.py's
stream_start.  Run:  python3 slowserve.py PORT [DIR]
"""

import argparse
import functools
import http.server
import json
import random
import struct
import sys
import threading
import time
import zlib

MAX_PAGE_SECONDS = 5.0
MAX_RES_SECONDS = 2.5


def rng_for(*parts):
    h = 2166136261
    for part in parts:
        for b in str(part).encode():
            h = ((h ^ b) * 16777619) & 0xFFFFFFFF
    return random.Random(h)


def chunked(handler, ctype, body, pauses, pieces):
    """Send body as chunked HTTP/1.1, in `pieces` (byte offsets), with
    `pauses[i]` slept before piece i.  Closes after the final chunk."""
    handler.protocol_version = "HTTP/1.1"
    handler.close_connection = True
    handler.send_response(200)
    handler.send_header("Content-Type", ctype)
    handler.send_header("Cache-Control", "no-cache")
    handler.send_header("Transfer-Encoding", "chunked")
    handler.send_header("Connection", "close")
    handler.end_headers()
    pos = 0
    for i, end in enumerate(pieces):
        if pauses[i]:
            time.sleep(pauses[i])
        part = body[pos:end]
        pos = end
        if part:
            handler.wfile.write(("%x\r\n" % len(part)).encode() + part + b"\r\n")
            handler.wfile.flush()
    handler.wfile.write(b"0\r\n\r\n")
    handler.wfile.flush()


def plan_pieces(rng, body, max_seconds, cap=100000, specials=()):
    """Cut points + pauses.  `specials` are byte offsets that must be
    isolated as a 1-byte piece (a byte in the middle of a tag, a
    UTF-8 character, </script, a comment, ...)."""
    cuts = set()
    pos = 0
    while pos < len(body):
        step = rng.choice([1, 1, 2, 3, 5, 8, 13, 21, 64, 128, 256, 1024,
                           4096, 16384, 65536, cap])
        pos += step
        if pos < len(body):
            cuts.add(pos)
    for s in specials:
        if 1 < s < len(body) - 1:
            cuts.add(s)
            cuts.add(s + 1)
    pieces = sorted(c for c in cuts if 0 < c < len(body)) + [len(body)]
    if not pieces:
        pieces = [len(body)]
    pauses = [rng.uniform(0.0, 0.4) for _ in pieces]
    total = sum(pauses)
    if total > max_seconds and total > 0:
        pauses = [p * max_seconds / total for p in pauses]
    return pieces, pauses


def png_bytes(rng, w=24, h=12):
    rows = b""
    for y in range(h):
        rows += b"\x00" + bytes(rng.randrange(256) for _ in range(w * 3))
    def chunk(kind, data):
        out = struct.pack(">I", len(data)) + kind + data
        return out + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows))
            + chunk(b"IEND", b""))


def el(rng, idx, indent=""):
    """One numbered, checkable element."""
    kind = rng.choice(["div", "p", "span", "div", "p", "section",
                       "article", "li"])
    cls = rng.choice(["c0", "c1", "c2", "c3", "c4", "c5", "c6", "c7", ""])
    attr = ' class="%s"' % cls if cls else ""
    if kind == "li":
        return '%s<li id="e%05d"%s>line %05d</li>' % (indent, idx, attr, idx)
    if kind == "span":
        return '%s<span id="e%05d"%s>line %05d</span>' % (indent, idx, attr, idx)
    return '%s<%s id="e%05d"%s>line %05d</%s>' % (indent, kind, idx, attr, idx, kind)


def make_mutator(rng, idx, seed):
    """Build one inline mutator script (kept separate so the tuple
    formatting stays explicit)."""
    pick = rng.randrange(7)
    if pick == 0:
        return ("<script>setTimeout(function(){var e=document.getElementById('e%05d');"
                "if(e){e.setAttribute('data-touched','1');var r=e.getBoundingClientRect();"
                "var cs=getComputedStyle(e);window.__m%05d=(isFinite(r.top)&&cs!=null);"
                "e.style.color='rgb(10,20,30)';}},0);</script>" % (idx, idx))
    if pick == 1:
        return ("<script>Promise.resolve().then(function(){var e=document.getElementById('e%05d');"
                "if(e){e.setAttribute('data-touched','1');var n=e.parentNode;"
                "if(n&&n.nextSibling)n.insertBefore(e,n.nextSibling);}});</script>" % idx)
    if pick == 2:
        return ("<script>var e=document.getElementById('s%02d');"
                "if(e){e.textContent='mutated %d';e.style.display='none';"
                "setTimeout(function(){e.style.display='';},30);}</script>" % (idx % 40, idx))
    if pick == 3:
        return ("<script>fetch('/res?seed=%d&k=api&n=%d').then(function(r){return r.text();})"
                ".then(function(t){var d=document.getElementById('s%02d');"
                "if(d)d.textContent='fetch '+t.length;}).catch(function(){});</script>"
                % (seed, idx % 7, idx % 40))
    if pick == 4:
        return ("<script>var im=document.createElement('img');"
                "im.src='/res?seed=%d&k=img&n=%d';im.onerror=function(){};"
                "var s=document.getElementById('s%02d');if(s)s.appendChild(im);</script>"
                % (seed, idx % 7, idx % 40))
    if pick == 5:
        return ("<script>var f=document.createElement('iframe');"
                "f.src='/res?seed=%d&k=frame&n=%d';f.style.width='120px';f.style.height='40px';"
                "var s=document.getElementById('s%02d');if(s)s.appendChild(f);"
                "setTimeout(function(){if(f.parentNode)f.parentNode.removeChild(f);},25);</script>"
                % (seed, idx % 7, idx % 40))
    return ("<script>var l=document.createElement('link');l.rel='stylesheet';"
            "l.href='/res?seed=%d&k=css&n=%d';l.onerror=function(){};"
            "document.head.appendChild(l);</script>" % (seed, idx % 7))


def make_page(seed):
    rng = rng_for("page", seed)
    roll = rng.random()
    if roll < 0.55:
        n = rng.randrange(200, 801)
    elif roll < 0.85:
        n = rng.randrange(800, 2001)
    else:
        n = rng.randrange(2000, 4001)
    big = rng.random() < 0.25  # some pages 100..400 KB
    out = []
    out.append("<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\">"
               "<title>loading</title>"
               "<script>addEventListener('error',function(e){"
               "if(e.target&&e.target.tagName==='IMG')e.target.__bad=true;},true);</script>")
    out.append("<!-- café ✓ comment in the middle of a UTF-8 character -->")
    if rng.random() < 0.7:
        out.append('<link rel="stylesheet" href="/res?seed=%d&k=css&n=0">' % seed)
    if rng.random() < 0.4:
        out.append('<link rel="stylesheet" href="/res?seed=%d&k=css&n=1">' % seed)
    if rng.random() < 0.5:
        out.append("<style>@import url('/res?seed=%d&k=cssimport&n=0');"
                   "body{font-family:sans-serif} .c1{float:left;width:120px}"
                   ".c2{display:flex} .c3{display:inline-block} "
                   ".c4{display:contents} .c5{background:#eee}"
                   ".c6{border:1px solid #999} .c7{padding:2px}</style>" % seed)
    if rng.random() < 0.5:
        out.append('<script src="/res?seed=%d&k=js&n=0"></script>' % seed)
    if rng.random() < 0.4:
        out.append('<script async src="/res?seed=%d&k=jsa&n=0"></script>' % seed)
    if rng.random() < 0.4:
        out.append('<script defer src="/res?seed=%d&k=jsd&n=0"></script>' % seed)
    if rng.random() < 0.4:
        out.append('<script type="module" src="/res?seed=%d&k=jsm&n=0"></script>' % seed)
    if rng.random() < 0.3:
        out.append('<script>document.write("<div id=\'w0\'>written while parsing</div>");</script>')
    out.append("</head><body>")
    out.append('<div id="scratch">')
    for i in range(40):
        out.append('<div id="s%02d" class="c5">scratch %02d café ✓</div>' % (i, i))
    out.append("</div>")
    if rng.random() < 0.5:
        out.append('<div id="shadowhost"></div>')
        out.append("<script>try{var h=document.getElementById('shadowhost');"
                   "var sh=h.attachShadow({mode:'open'});"
                   "sh.innerHTML='<div>shadow one</div><div>shadow two café</div>';"
                   "}catch(e){}</script>")
    if rng.random() < 0.4:
        out.append('<template id="tmpl"><div>t-one</div><div>t-two</div></template>')
    idx = 1
    # emit `n` numbered elements in varied containers
    while idx <= n:
        container = rng.randrange(8)
        if container == 0:  # plain run
            for _ in range(rng.randrange(5, 25)):
                if idx > n:
                    break
                out.append(el(rng, idx)); idx += 1
        elif container == 1:  # flex
            out.append('<div class="c2" style="display:flex">')
            for _ in range(rng.randrange(3, 10)):
                if idx > n:
                    break
                out.append(el(rng, idx)); idx += 1
            out.append("</div>")
        elif container == 2:  # table
            out.append("<table>")
            while idx <= n and rng.random() < 0.85:
                out.append("<tr>")
                for _ in range(rng.randrange(2, 5)):
                    if idx > n:
                        break
                    out.append('<td id="e%05d">line %05d</td>' % (idx, idx)); idx += 1
                out.append("</tr>")
            out.append("</table>")
        elif container == 3:  # list
            out.append("<ul>")
            for _ in range(rng.randrange(4, 14)):
                if idx > n:
                    break
                out.append(el(rng, idx, "  ")); idx += 1
            out.append("</ul>")
        elif container == 4:  # display:contents wrapper
            out.append('<div class="c4">')
            for _ in range(rng.randrange(3, 9)):
                if idx > n:
                    break
                out.append(el(rng, idx)); idx += 1
            out.append("</div>")
        elif container == 5:  # float / inline-block run
            for _ in range(rng.randrange(3, 8)):
                if idx > n:
                    break
                out.append(el(rng, idx)); idx += 1
        elif container == 6:  # form
            out.append('<form><input type="text" id="f%d" value="v%d">'
                       % (idx, idx))
            for _ in range(rng.randrange(2, 6)):
                if idx > n:
                    break
                out.append(el(rng, idx)); idx += 1
            out.append('<button type="button" id="b%d">go</button></form>' % idx)
        else:  # media / frames
            if idx <= n:
                out.append('<img id="e%05d" src="/res?seed=%d&k=img&n=%d" alt="line %05d">'
                           % (idx, seed, idx % 5, idx)); idx += 1
            if rng.random() < 0.5:
                out.append('<iframe src="/frame?seed=%d&n=%d" style="width:160px;height:50px"></iframe>'
                           % (seed, idx % 5))
            for _ in range(rng.randrange(2, 6)):
                if idx > n:
                    break
                out.append(el(rng, idx)); idx += 1
        if rng.random() < 0.35 and idx <= n:
            out.append(make_mutator(rng, idx, seed))
        if big and rng.random() < 0.05:
            out.append("<!-- " + "padding " * 400 + " -->")
    # final checker: text, then layout rebuild comparison, then title L9
    out.append("""<script>
window.__l9 = function(){
  var bad = [], els = document.querySelectorAll('[id^="e"]');
  for (var i=0;i<els.length;i++){
    var e=els[i];
    if (e.tagName==='IMG'){ continue; }
    if (e.getAttribute('data-touched')) continue;
    var want='line '+e.id.slice(1);
    if ((e.textContent||'').trim()!==want) bad.push(e.id+':'+(e.textContent||'').trim());
  }
  var all=document.querySelectorAll('[id^="e"]');
  function snap(){
    var d={};
    for (var j=0;j<all.length;j++){
      var r=all[j].getBoundingClientRect();
      d[all[j].id]=Math.round(r.top)+','+Math.round(r.left)+','+Math.round(r.width)+','+Math.round(r.height);
    }
    return d;
  }
  function same(a,b){ for (var k in a) if (a[k]!==b[k]) return false; return true; }
  function rebuild(first){
    var b=document.body;
    b.style.display='none';
    void b.offsetHeight;
    b.style.display='';
    setTimeout(function(){
      var now=snap(), diffs=0, firstBad='';
      for (var k in first) if (now[k]!==first[k]){ diffs++; if(!firstBad) firstBad=k+' '+first[k]+' -> '+now[k]; }
      if (bad.length) document.title='L9 FAIL text '+bad.length+' '+bad.slice(0,3).join(';');
      else if (diffs) document.title='L9 FAIL layout '+diffs+'/'+all.length+' '+firstBad;
      else document.title='L9 ok '+all.length+' elements seed %d';
    }, 300);
  }
  // wait for a stable snapshot first: pictures still arriving move
  // rectangles without any rebuild being at fault
  var s1=snap();
  setTimeout(function(){
    var s2=snap();
    if (same(s1,s2)) rebuild(s2);
    else setTimeout(function(){
      var s3=snap();
      if (same(s2,s3)) rebuild(s3);
      else document.title=bad.length ? ('L9 FAIL text '+bad.length) : 'L9 FAIL unstable';
    }, 700);
  }, 700);
};
// A picture is only fetched when it comes near the screen: bring each one
// there and wait until it has loaded or failed (the first script counts
// the errors), so that none arrives during the comparison.
function __l9_images(){
  var im=[].slice.call(document.querySelectorAll('img')), i=0, polls=0;
  (function next(){
    while (i<im.length && (im[i].naturalWidth>0 || im[i].__bad || !im[i].isConnected || polls>=60)) { i++; polls=0; }
    if (i>=im.length) { scrollTo(0,0); setTimeout(window.__l9,300); return; }
    if (polls++===0) im[i].scrollIntoView();
    setTimeout(next,50);
  })();
}
if (document.readyState==='complete') setTimeout(__l9_images,200);
else window.addEventListener('load', function(){ setTimeout(__l9_images,200); });
</script>""" % seed)
    out.append("</body></html>")
    body = "\n".join(out).encode("utf-8", "replace")
    # specials: a byte inside '</script', inside a tag, inside a UTF-8
    # character, inside an attribute value
    specials = []
    # patch 984 (held from 943): the UTF-8 cut is between the two bytes
    # of the e-acute (caf + 0xc3 0xa9), not before the f
    for needle, off in ((b"</script", 2), (b"<div", 2), (b"caf\xc3", 4),
                        (b'id="e', 2), (b"<!--", 2)):
        p = body.find(needle)
        if p >= 0:
            specials.append(p + off)
    return body, specials


def make_frame(seed, n):
    body = ("<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>frame</title></head>"
            "<body><div>f line 1 café</div><div>f line 2</div><div>f line 3</div>"
            "<script>var e=document.createElement('div');e.textContent='f line 4';"
            "document.body.appendChild(e);</script></body></html>").encode()
    return body


def res_body(seed, kind, n):
    """(status, ctype, body, cut) -- cut means send half then close."""
    r = rng_for("res", seed, kind, n)
    if r.random() < 0.08:
        return 404, "text/plain", b"not here\n", False
    cut = r.random() < 0.07
    if kind in ("css", "cssimport"):
        body = ("/* res %s %d */ .c0{margin:1px} .c3{padding:1px} "
                "div{line-height:1.2} .s{color:#333}\n" % (kind, n)).encode()
        if kind == "cssimport":
            body = ("@import url('/res?seed=%d&k=css&n=9');\n" % seed) + body.decode().encode()
        return 200, "text/css", body, cut
    if kind in ("js", "jsa", "jsd"):
        body = ("window.__res%s=%d; setTimeout(function(){var d=document.getElementById('s03');"
                "if(d)d.textContent='res %s %d';},10);\n" % (kind, n, kind, n)).encode()
        return 200, "text/javascript", body, cut
    if kind == "jsm":
        return 200, "text/javascript", ("export const v=%d; window.__resjsm=%d;\n" % (n, n)).encode(), cut
    if kind == "img":
        return 200, "image/png", png_bytes(r, 24, 12), cut
    if kind == "frame":
        return 200, "text/html; charset=utf-8", make_frame(seed, n), cut
    if kind == "api":
        return 200, "application/json", json.dumps({"seed": seed, "k": kind, "n": n}).encode(), cut
    return 404, "text/plain", b"unknown kind\n", False


class Quiet(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, fmt, *args):
        sys.stderr.write("slowserve %s %s\n" % (self.server.server_port, fmt % args))

    def do_GET(self):
        try:
            self._get()
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # keep the server alive for other seeds
            sys.stderr.write("slowserve error: %r\n" % (exc,))

    def _get(self):
        from urllib.parse import urlparse, parse_qs
        u = urlparse(self.path)
        q = parse_qs(u.query)
        seed = int(q.get("seed", ["1"])[0])
        if u.path == "/page":
            body, specials = make_page(seed)
            pieces, pauses = plan_pieces(rng_for("cuts", seed), body, MAX_PAGE_SECONDS,
                                         specials=specials)
            chunked(self, "text/html; charset=utf-8", body, pauses, pieces)
            return
        if u.path == "/frame":
            body = make_frame(seed, int(q.get("n", ["0"])[0]))
            pieces, pauses = plan_pieces(rng_for("fcuts", seed), body, 1.5)
            chunked(self, "text/html; charset=utf-8", body, pauses, pieces)
            return
        if u.path == "/res":
            kind = q.get("k", ["css"])[0]
            n = int(q.get("n", ["0"])[0])
            status, ctype, body, cut = res_body(seed, kind, n)
            if status != 200:
                self.send_response(status)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body)
                return
            if cut:
                # a complete header block, half the body, then gone
                self.protocol_version = "HTTP/1.1"
                self.close_connection = True
                self.send_response(200)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body[:max(1, len(body) // 2)])
                self.wfile.flush()
                self.connection.close()
                return
            pieces, pauses = plan_pieces(rng_for("rcuts", seed, kind, n), body,
                                         MAX_RES_SECONDS)
            chunked(self, ctype, body, pauses, pieces)
            return
        self.send_response(404)
        self.end_headers()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("port", type=int)
    a = ap.parse_args()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", a.port), Quiet)
    srv.daemon_threads = True
    print("slowserve: listening on %d" % a.port, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
