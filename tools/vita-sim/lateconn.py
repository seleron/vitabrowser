#!/usr/bin/env python3
"""lateconn.py PORT SECONDS PAGE: a server that does not answer at first (unit 873).

Its queue of connections is full until SECONDS after the browser's first
attempt, so Linux drops the attempts, as when packets are lost on the way. Then
it serves PAGE to everybody. Says on stdout when the browser came.
"""
import socket
import sys
import threading
import time

port, hold, page = int(sys.argv[1]), float(sys.argv[2]), open(sys.argv[3], 'rb').read()
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('127.0.0.1', port))
s.listen(0)
fill = []
for i in range(3):
    c = socket.socket()
    c.setblocking(False)
    try:
        c.connect(('127.0.0.1', port))
    except BlockingIOError:
        pass
    fill.append(c)


def attempts():
    """How many connections to the port are being tried."""
    n = 0
    with open('/proc/net/tcp') as f:
        for line in f.readlines()[1:]:
            w = line.split()
            n += w[2].endswith(':%04X' % port) and w[3] == '02'
    return n


time.sleep(0.1)
own = attempts()
print('full', flush=True)
while attempts() <= own:
    time.sleep(0.01)
t0 = time.monotonic()
time.sleep(hold)
for c in fill:
    c.close()
s.listen(50)


def serve(c):
    try:
        c.settimeout(5)
        if c.recv(9999):
            print('asked after %.1f s' % (time.monotonic() - t0), flush=True)
            c.sendall(b'HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\n'
                      b'Connection: close\r\n\r\n' % len(page) + page)
    except OSError:
        pass
    c.close()


while True:
    c, _ = s.accept()
    threading.Thread(target=serve, args=(c,), daemon=True).start()
