#!/bin/sh
# Runs every experiment of the article. The loss experiments run in parallel: they are slow and
# use little CPU. The fast-link experiment runs alone afterwards.
set -eu
cd "$(dirname "$0")"
mkdir -p results logs

# One short run first: it builds the client image and creates the test files.
./bench.sh haproxy cubic check

./bench.sh haproxy cubic grid >logs/haproxy-cubic-grid.log 2>&1 &
./bench.sh haproxy bbr grid >logs/haproxy-bbr-grid.log 2>&1 &
PROTOS=--http3-only ./bench.sh haproxy bbr grid 8m >logs/haproxy-bbr-w8m-grid.log 2>&1 &
./bench.sh caddy cubic grid >logs/caddy-cubic-grid.log 2>&1 &
PROTOS=--http2 ./bench.sh caddy bbr grid >logs/caddy-bbr-grid.log 2>&1 &
./bench.sh haproxy cubic page >logs/haproxy-cubic-page.log 2>&1 &
./bench.sh haproxy bbr page >logs/haproxy-bbr-page.log 2>&1 &
./bench.sh haproxy cubic rate >logs/haproxy-cubic-rate.log 2>&1 &
./bench.sh haproxy bbr rate >logs/haproxy-bbr-rate.log 2>&1 &
./bench.sh caddy cubic rate >logs/caddy-cubic-rate.log 2>&1 &
./bench.sh haproxy cubic stream >logs/haproxy-cubic-stream.log 2>&1 &
./bench.sh haproxy bbr stream >logs/haproxy-bbr-stream.log 2>&1 &
./bench.sh caddy cubic stream >logs/caddy-cubic-stream.log 2>&1 &
wait

./bench.sh haproxy cubic fast >logs/haproxy-cubic-fast.log 2>&1
./bench.sh caddy cubic fast >logs/caddy-cubic-fast.log 2>&1
echo ALL-DONE
