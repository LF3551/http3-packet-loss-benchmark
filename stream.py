#!/usr/bin/env python3
"""Steady stream of small requests on ONE connection; prints one latency per line.

    stream.py <h2|h3> <url> <resolve> <requests per second> <seconds>

Every request is a new stream on the same HTTP/2 or HTTP/3 connection. The rate is far below
what the link can carry, so a slow answer means a lost packet and the wait behind it,
never a full pipe. Output: "<send time s>,<latency ms>,<http version>".
"""
import sys
import time

import pycurl

proto, url, resolve, rps, seconds = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4]), float(sys.argv[5])
VERSION = pycurl.CURL_HTTP_VERSION_3ONLY if proto == "h3" else pycurl.CURL_HTTP_VERSION_2TLS

multi = pycurl.CurlMulti()
multi.setopt(pycurl.M_PIPELINING, pycurl.PIPE_MULTIPLEX)
multi.setopt(pycurl.M_MAX_HOST_CONNECTIONS, 1)


def request():
    c = pycurl.Curl()
    c.setopt(pycurl.URL, url)
    c.setopt(pycurl.RESOLVE, [resolve])
    c.setopt(pycurl.HTTP_VERSION, VERSION)
    c.setopt(pycurl.SSL_VERIFYPEER, 0)
    c.setopt(pycurl.SSL_VERIFYHOST, 0)
    c.setopt(pycurl.PIPEWAIT, 1)
    c.setopt(pycurl.WRITEFUNCTION, lambda data: len(data))
    c.setopt(pycurl.TIMEOUT, 60)
    c.sent = time.monotonic()
    multi.add_handle(c)
    return c


def pump(until):
    """Drive transfers until the given monotonic time; yield finished handles."""
    done = []
    while True:
        while multi.perform()[0] == pycurl.E_CALL_MULTI_PERFORM:
            pass
        _, ok, failed = multi.info_read()
        done.extend(ok)
        done.extend(h for h, _, _ in failed)
        left = until - time.monotonic()
        if left <= 0:
            return done
        multi.select(min(left, 0.005))


# Warm-up: open the connection before the clock starts.
first = request()
finished = []
while first not in finished:
    finished = pump(time.monotonic() + 0.01)
multi.remove_handle(first)
first.close()

start = time.monotonic()
total = int(rps * seconds)
sent = 0
open_handles = set()
connects = 0
while sent < total or open_handles:
    now = time.monotonic()
    if sent < total and now >= start + sent / rps:
        open_handles.add(request())
        sent += 1
        continue
    deadline = start + sent / rps if sent < total else now + 0.01
    for h in pump(deadline):
        if h not in open_handles:
            continue
        latency = h.getinfo(pycurl.TOTAL_TIME) * 1000
        code = h.getinfo(pycurl.RESPONSE_CODE)
        version = h.getinfo(pycurl.INFO_HTTP_VERSION)
        connects += h.getinfo(pycurl.NUM_CONNECTS)
        print(f"{h.sent - start:.3f},{latency:.1f},{version if code == 200 else 'fail'}")
        open_handles.discard(h)
        multi.remove_handle(h)
        h.close()
print(f"# new connections during the run: {connects}", file=sys.stderr)
