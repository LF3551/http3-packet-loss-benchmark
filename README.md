# http3-packet-loss-benchmark

Scripts behind the article
[At 2% Packet Loss HTTP/3 Took 47 Seconds and HTTP/2 Took 49. One Setting Made Both Under 3.](https://www.alekseialeinikov.com/en/blog/topics/devops/http3-vs-http2-packet-loss-quic-benchmark)

The question: when packets get lost, is HTTP/3 (QUIC) faster than HTTP/2 (TCP), or does the
congestion control algorithm decide? The lab serves the same files over both protocols from one
server and changes one thing at a time: the protocol, the algorithm (CUBIC or BBR), the loss rate
and the round-trip time.

## Layout

```text
client ── net A ── router ── net B ── server
                   netem: delay + loss in both directions
```

Three containers on one Linux host. Loss and delay are applied on the router, never on the
sender's own interface, and segmentation offloads are switched off so that netem sees real
packets. `./bench.sh haproxy cubic check` prints the router's packet counters after one HTTP/2
and one HTTP/3 download, so you can confirm that both lose the share you asked for.

| Piece | Image |
| --- | --- |
| HAProxy (HTTP/2 over TCP, HTTP/3 over QUIC, `quic-cc-algo` selectable) | `haproxy:3.2.29` |
| Caddy (file backend for HAProxy, or the server itself) | `caddy:2.11.9` |
| Client | curl 8.14.1 from Debian trixie, pycurl for the request stream |

## Run

Linux with Docker, root, and the `tcp_bbr` and `sch_netem` kernel modules. Docker Desktop on
macOS will not do: its kernel has no BBR. A small Ubuntu VM is enough.

```bash
sudo ./bench.sh haproxy cubic check     # sanity check, 1 minute
sudo ./run-all.sh                       # everything, about 45 minutes
python3 analyze.py results              # the tables
```

One experiment at a time:

```bash
sudo ./bench.sh <haproxy|caddy> <cubic|bbr> <grid|page|rate|stream|fast|check> [quic-window]
```

| Experiment | What it does |
| --- | --- |
| `grid` | One 5 MB file. Loss 0, 0.5, 1, 2, 5 % at 20 and 100 ms round trip, five runs per cell. |
| `rate` | The same file through a 10 Mbit/s bottleneck with a 100-packet queue, loss 0, 1, 2 %. |
| `page` | 100 objects of 50 KB as parallel streams on one connection. |
| `stream` | 20 requests per second for a 2 KB object on one connection, 60 s, latency of every request. |
| `fast` | One 200 MB file with no emulation and offloads on; CPU time of server and client. |

The `cc` argument sets the TCP algorithm of the server container. With HAProxy it also sets the
QUIC algorithm. Caddy's QUIC library has one built-in controller, so for Caddy the argument only
changes HTTP/2.

## Notes

- Results land in `results/*.csv`, one line per transfer. They are not part of this repository.
- Environment variables: `RUNS`, `LOSSES`, `RTTS`, `PROTOS`, `HAPROXY_IMAGE`, `CADDY_IMAGE`.
- Random loss from netem is not the same as loss from a full queue. The `rate` experiment adds a
  real bottleneck; competing flows on one link are not covered.
- A self-signed certificate is generated on first run; the client skips verification.
