#!/usr/bin/env python3
"""Unit 878: a page whose modules each take a while to come.

Usage: modsrv.py PORT DELAY_MS PAGE
/ is PAGE; /m/N.js a module that imports /m/shared.js and exports N, sent
DELAY_MS after it was asked for. At SIGTERM: the number of connections made
and of modules asked for."""
import http.server, os, signal, socketserver, sys, threading, time

port, delay, page = int(sys.argv[1]), int(sys.argv[2]) / 1000, sys.argv[3]
lock, count = threading.Lock(), {'connections': 0, 'modules': 0}


def add(what):
    with lock:
        count[what] += 1


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def setup(self):
        add('connections')
        super().setup()

    def log_message(self, *a):
        pass

    def do_GET(self):
        path, status, kind = self.path.split('?')[0], 200, 'text/javascript'
        name = path[3:-3]
        if path == '/':
            body, kind = open(page, 'rb').read(), 'text/html'
        elif path.startswith('/m/') and path.endswith('.js'):
            add('modules')
            time.sleep(delay)
            body = (b'export const s = {};' if name == 'shared' else
                    b'import { s } from "./shared.js"; s[%s] = 1; '
                    b'export const n = %s;' % (name.encode(), name.encode()))
        else:
            body, status = b'', 404
        self.send_response(status)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


def stop(*a):
    print('%(connections)d connections, %(modules)d modules' % count, flush=True)
    os._exit(0)


signal.signal(signal.SIGTERM, stop)
Server(('127.0.0.1', port), Handler).serve_forever()
