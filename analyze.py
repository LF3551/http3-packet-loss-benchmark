#!/usr/bin/env python3
"""Print the tables of the article from results/*.csv (medians, with min and max)."""
import csv
import glob
import statistics
import sys
from collections import defaultdict

folder = sys.argv[1] if len(sys.argv) > 1 else "results"
PROTO = {"--http2": "h2", "--http3-only": "h3"}


def rows(pattern):
    for path in sorted(glob.glob(f"{folder}/{pattern}")):
        with open(path, newline="") as fh:
            for r in csv.DictReader(fh):
                # A file that is still being written can end in half a line.
                if r.get("proto") in PROTO and None not in r.values():
                    yield r


def label(r):
    window = f" w={r['window']}" if r["window"] else ""
    cc = r["cc"]
    if r["server"] == "caddy" and r["proto"] == "--http3-only":
        cc = "newreno*"  # quic-go has one built-in controller; the cc argument only sets TCP
    return f"{r['server']} {PROTO[r['proto']]} {cc}{window}"


def summary(values):
    return f"{statistics.median(values):7.2f} ({min(values):.2f}-{max(values):.2f})"


def single_file(exp, pattern):
    cells = defaultdict(list)
    fails = 0
    for r in rows(pattern):
        if r["http"] == "fail" or r["size"] != "5242880":
            fails += 1
            continue
        cells[(int(r["rtt_ms"]), label(r), float(r["loss_pct"]))].append(float(r["total_s"]))
    if not cells:
        return
    for rtt in sorted({k[0] for k in cells}):
        losses = sorted({k[2] for k in cells if k[0] == rtt})
        print(f"\n== {exp}: 5 MB file, round trip {rtt} ms, seconds: median (min-max) ==")
        print(f"{'':26}" + "".join(f"{str(l) + ' %':>24}" for l in losses))
        for name in sorted({k[1] for k in cells if k[0] == rtt}):
            line = "".join(f"{summary(cells[(rtt, name, l)]):>24}" if cells.get((rtt, name, l)) else f"{'-':>24}" for l in losses)
            print(f"{name:26}{line}")
    print(f"failed or short transfers: {fails}")


def handshake():
    cells = defaultdict(list)
    for r in rows("*-grid.csv"):
        if r["http"] != "fail" and float(r["loss_pct"]) == 0:
            cells[(int(r["rtt_ms"]), r["server"], PROTO[r["proto"]])].append(float(r["appconnect_s"]) * 1000)
    if cells:
        print("\n== handshake at 0 % loss, ms (median) ==")
        for key in sorted(cells):
            print(f"rtt {key[0]:>3} ms  {key[1]:8} {key[2]}  {statistics.median(cells[key]):7.1f}")


def page():
    runs = defaultdict(list)
    conns = defaultdict(int)
    for r in rows("*-page.csv"):
        key = (label(r), float(r["loss_pct"]), r["run"])
        runs[key].append(float(r["total_s"]))
        conns[key] += int(r["connects"])
    if not runs:
        return
    cells = defaultdict(lambda: defaultdict(list))
    for (name, loss, _run), times in runs.items():
        times.sort()
        cell = cells[(name, loss)]
        cell["objects"].append(len(times))
        cell["median"].append(statistics.median(times))
        cell["p95"].append(times[int(len(times) * 0.95) - 1])
        cell["last"].append(times[-1])
        cell["conns"].append(conns[(name, loss, _run)])
    print("\n== page: 100 objects of 50 KB, round trip 100 ms, median over runs ==")
    print(f"{'':22}{'loss':>6}{'objects':>9}{'conns':>7}{'median obj':>12}{'p95 obj':>10}{'page done':>11}")
    for (name, loss) in sorted(cells):
        c = cells[(name, loss)]
        print(
            f"{name:22}{loss:>6}{statistics.median(c['objects']):>9.0f}{statistics.median(c['conns']):>7.0f}"
            f"{statistics.median(c['median']):>12.2f}{statistics.median(c['p95']):>10.2f}{statistics.median(c['last']):>11.2f}"
        )


def fast():
    cells = defaultdict(lambda: defaultdict(list))
    for r in rows("*-fast.csv"):
        if r["size"] != "209715200":
            continue
        c = cells[label(r)]
        c["time"].append(float(r["total_s"]))
        c["client"].append(float(r["client_user_s"]) + float(r["client_sys_s"]))
        c["server"].append(float(r["server_cpu_ms"]) / 1000)
    if cells:
        print("\n== fast link: 200 MB file, no emulation, medians ==")
        print(f"{'':22}{'seconds':>9}{'Mbit/s':>9}{'server CPU s':>14}{'client CPU s':>14}")
        for name in sorted(cells):
            c = cells[name]
            t = statistics.median(c["time"])
            print(f"{name:22}{t:>9.2f}{200 * 8 / t:>9.0f}{statistics.median(c['server']):>14.2f}{statistics.median(c['client']):>14.2f}")


def stream():
    cells = defaultdict(list)
    fails = defaultdict(int)
    for r in rows("*-stream.csv"):
        key = (label(r), float(r["loss_pct"]))
        if r["http"] == "fail":
            fails[key] += 1
            continue
        cells[key].append(float(r["latency_ms"]))
    if not cells:
        return
    print("\n== stream: 20 requests/s of 2 KB on one connection, round trip 100 ms, latency in ms ==")
    print(f"{'':22}{'loss':>6}{'n':>7}{'p50':>8}{'p90':>8}{'p95':>8}{'p99':>8}{'max':>8}{'>150 ms':>10}{'failed':>8}")
    for key in sorted(cells):
        v = sorted(cells[key])
        q = lambda f: v[min(len(v) - 1, int(len(v) * f))]
        slow = 100 * sum(1 for x in v if x > 150) / len(v)
        print(f"{key[0]:22}{key[1]:>6}{len(v):>7}{q(0.5):>8.0f}{q(0.9):>8.0f}{q(0.95):>8.0f}{q(0.99):>8.0f}{v[-1]:>8.0f}{slow:>9.1f}%{fails[key]:>8}")


single_file("grid", "*-grid.csv")
handshake()
single_file("rate (10 Mbit/s bottleneck)", "*-rate.csv")
page()
stream()
fast()
