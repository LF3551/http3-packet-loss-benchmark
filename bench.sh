#!/bin/sh
# HTTP/2 vs HTTP/3 under packet loss, with the congestion control algorithm as a variable.
#
#   sudo ./bench.sh <server> <cc> <experiment> [quic-window]
#
#   server      haproxy | caddy
#   cc          cubic | bbr    TCP algorithm of the server; for haproxy also the QUIC algorithm
#   experiment  grid   one 5 MB file, loss x round-trip time
#               page   100 objects of 50 KB on one connection
#               rate   one 5 MB file through a 10 Mbit/s bottleneck
#               stream 20 requests per second for 2 KB each on one connection, latency per request
#               fast   one 200 MB file, no emulation, with server and client CPU time
#               check  short run that prints the netem packet counters
#   quic-window haproxy only: maximum QUIC congestion window, for example 8m
#
# Needs Linux with Docker, the tcp_bbr and sch_netem modules, and root.
set -eu

SERVER=${1:?server}
CC=${2:?cc}
EXP=${3:?experiment}
WINDOW=${4:-}
RUNS=${RUNS:-5}
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$PWD/results}
DATA=${DATA:-/tmp/h3bench-data}
HAPROXY_IMAGE=${HAPROXY_IMAGE:-haproxy:3.2.29}
CADDY_IMAGE=${CADDY_IMAGE:-caddy:2.11.9}
TAG="$SERVER-$CC${WINDOW:+-w$WINDOW}-$EXP"
NETA="h3b-a-$TAG"
NETB="h3b-b-$TAG"
RTR="h3b-rtr-$TAG"
SUB=$((20 + $(printf %s "$TAG" | cksum | cut -d' ' -f1) % 200))
SRV="h3b-srv-$TAG"
BE="h3b-be-$TAG"
TC="h3b-tc-$TAG"
CLI="h3b-cli-$TAG"
CSV="$OUT/$TAG.csv"
RESOLVE="--resolve srv:443:10.$SUB.2.10"

log() { echo "[$TAG] $*" >&2; }

cleanup() {
    docker rm -f "$CLI" "$RTR" "$TC" "$BE" "$SRV" >/dev/null 2>&1 || true
    docker network rm "$NETA" "$NETB" >/dev/null 2>&1 || true
}
trap cleanup EXIT

prepare() {
    modprobe tcp_bbr
    modprobe sch_netem
    mkdir -p "$OUT" "$DATA/www/obj" "$DATA/certs"
    if [ ! -f "$DATA/www/200m.bin" ]; then
        dd if=/dev/urandom of="$DATA/www/5m.bin" bs=1M count=5 2>/dev/null
        dd if=/dev/urandom of="$DATA/www/200m.bin" bs=1M count=200 2>/dev/null
        i=1
        while [ $i -le 100 ]; do
            dd if=/dev/urandom of="$DATA/www/obj/$(printf %03d $i).bin" bs=1K count=50 2>/dev/null
            i=$((i + 1))
        done
    fi
    [ -f "$DATA/www/2k.bin" ] || dd if=/dev/urandom of="$DATA/www/2k.bin" bs=1K count=2 2>/dev/null
    if [ ! -f "$DATA/certs/srv.pem" ]; then
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
            -keyout "$DATA/certs/key.pem" -out "$DATA/certs/cert.pem" -days 30 \
            -subj /CN=srv -addext subjectAltName=DNS:srv 2>/dev/null
        cat "$DATA/certs/cert.pem" "$DATA/certs/key.pem" >"$DATA/certs/srv.pem"
        chmod 644 "$DATA/certs/"*.pem
    fi
    if ! docker image inspect h3bench-client2 >/dev/null 2>&1; then
        docker build -q -t h3bench-client2 - >/dev/null <<'EOF'
FROM debian:trixie-slim
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends curl ca-certificates iproute2 ethtool time python3 python3-pycurl >/dev/null && rm -rf /var/lib/apt/lists/*
EOF
    fi
}

start() {
    cleanup
    # client -- net A -- router -- net B -- server. Loss and delay live on the router,
    # so netem never touches the network stack of the sender.
    docker network create --internal --subnet "10.$SUB.1.0/24" "$NETA" >/dev/null
    docker network create --internal --subnet "10.$SUB.2.0/24" "$NETB" >/dev/null
    if [ "$SERVER" = haproxy ]; then
        algo="$CC${WINDOW:+($WINDOW)}"
        gso="    tune.quic.disable-udp-gso"
        [ "$EXP" = fast ] && gso=""
        cat >"$DATA/haproxy-$TAG.cfg" <<EOF
global
    log stdout format raw local0 notice
$gso
defaults
    mode http
    timeout connect 5s
    timeout client 900s
    timeout server 900s
frontend fe
    bind :443 ssl crt /certs/srv.pem alpn h2,http/1.1
    bind quic4@:443 ssl crt /certs/srv.pem alpn h3 quic-cc-algo $algo
    default_backend be
backend be
    server s1 127.0.0.1:8080
EOF
        printf 'http://:8080 {\n\tbind 127.0.0.1\n\troot * /www\n\tfile_server\n}\n' >"$DATA/Caddyfile-$TAG"
        docker run -d --name "$SRV" --user root --network "$NETB" --ip "10.$SUB.2.10" \
            --sysctl net.ipv4.tcp_congestion_control="$CC" \
            -v "$DATA/haproxy-$TAG.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" \
            -v "$DATA/certs:/certs:ro" "$HAPROXY_IMAGE" >/dev/null
        docker run -d --name "$BE" --network "container:$SRV" \
            -v "$DATA/Caddyfile-$TAG:/etc/caddy/Caddyfile:ro" -v "$DATA/www:/www:ro" "$CADDY_IMAGE" >/dev/null
    else
        printf '{\n\tauto_https disable_redirects\n}\nsrv:443 {\n\ttls /certs/cert.pem /certs/key.pem\n\troot * /www\n\tfile_server\n}\n' >"$DATA/Caddyfile-$TAG"
        gsoenv="QUIC_GO_DISABLE_GSO=true"
        [ "$EXP" = fast ] && gsoenv="QUIC_GO_DISABLE_GSO=false"
        docker run -d --name "$SRV" --network "$NETB" --ip "10.$SUB.2.10" \
            --sysctl net.ipv4.tcp_congestion_control="$CC" -e "$gsoenv" \
            -v "$DATA/Caddyfile-$TAG:/etc/caddy/Caddyfile:ro" \
            -v "$DATA/certs:/certs:ro" -v "$DATA/www:/www:ro" "$CADDY_IMAGE" >/dev/null
    fi
    # Sidecar in the server's network namespace: it owns routes and ethtool for the server side.
    docker run -d --name "$TC" --network "container:$SRV" --cap-add NET_ADMIN h3bench-client2 sleep infinity >/dev/null
    docker run -d --name "$CLI" --network "$NETA" --ip "10.$SUB.1.10" --cap-add NET_ADMIN h3bench-client2 sleep infinity >/dev/null
    docker run -d --name "$RTR" --network "$NETA" --ip "10.$SUB.1.2" --cap-add NET_ADMIN \
        --sysctl net.ipv4.ip_forward=1 h3bench-client2 sleep infinity >/dev/null
    docker network connect --ip "10.$SUB.2.2" "$NETB" "$RTR"
    docker exec "$CLI" ip route add "10.$SUB.2.0/24" via "10.$SUB.1.2"
    docker exec "$TC" ip route add "10.$SUB.1.0/24" via "10.$SUB.2.2"
    # Router interfaces: TOCLI faces the client, TOSRV faces the server.
    TOCLI=$(docker exec "$RTR" sh -c "ip -o -4 addr show | grep '10.$SUB.1.2/' | cut -d' ' -f2")
    TOSRV=$(docker exec "$RTR" sh -c "ip -o -4 addr show | grep '10.$SUB.2.2/' | cut -d' ' -f2")
    if [ "$EXP" != fast ]; then
        # Without this the kernel passes 64 KB bundles and one "lost packet" is 40 real ones.
        docker exec "$TC" ethtool -K eth0 tso off gso off gro off >/dev/null
        docker exec "$CLI" ethtool -K eth0 tso off gso off gro off >/dev/null
        docker exec "$RTR" ethtool -K "$TOCLI" tso off gso off gro off >/dev/null
        docker exec "$RTR" ethtool -K "$TOSRV" tso off gso off gro off >/dev/null
    fi
    sleep 4
    docker exec "$CLI" curl -sk --http2 $RESOLVE -o /dev/null https://srv/5m.bin
    log "server: $(docker exec "$SRV" sh -c 'haproxy -v 2>/dev/null | head -1 || caddy version') | tcp=$(docker exec "$TC" cat /proc/sys/net/ipv4/tcp_congestion_control)"
}

# netem <loss %> <round-trip ms> [extra netem arguments for the server-to-client direction]
netem() {
    half=$(($2 / 2))
    extra=${3:-limit 100000}
    docker exec "$RTR" tc qdisc replace dev "$TOCLI" root netem delay "${half}ms" loss "$1%" $extra
    docker exec "$RTR" tc qdisc replace dev "$TOSRV" root netem delay "${half}ms" loss "$1%" limit 100000
}

fetch() { # <proto flag> <url> -> "http_version,size,appconnect,ttfb,total"
    docker exec "$CLI" curl -sk "$1" $RESOLVE --max-time 900 -o /dev/null \
        -w '%{http_version},%{size_download},%{time_appconnect},%{time_starttransfer},%{time_total}' "$2" || echo "fail,0,0,0,0"
}

protos() {
    if [ "${PROTOS:-}" ]; then echo "$PROTOS"; else echo "--http2 --http3-only"; fi
}

exp_grid() {
    echo "exp,server,cc,window,proto,rtt_ms,loss_pct,run,http,size,appconnect_s,ttfb_s,total_s" >"$CSV"
    for rtt in ${RTTS:-20 100}; do
        for loss in ${LOSSES:-0 0.5 1 2 5}; do
            netem "$loss" "$rtt"
            for p in $(protos); do
                r=1
                while [ $r -le "$RUNS" ]; do
                    echo "grid,$SERVER,$CC,$WINDOW,$p,$rtt,$loss,$r,$(fetch "$p" https://srv/5m.bin)" >>"$CSV"
                    r=$((r + 1))
                done
                log "rtt=$rtt loss=$loss $p done"
            done
        done
    done
}

exp_rate() {
    echo "exp,server,cc,window,proto,rtt_ms,loss_pct,run,http,size,appconnect_s,ttfb_s,total_s" >"$CSV"
    for loss in ${LOSSES:-0 1 2}; do
        # The bottleneck: 10 Mbit/s with a 100-packet queue towards the client.
        netem "$loss" 50 "rate 10mbit limit 100"
        for p in $(protos); do
            r=1
            while [ $r -le "$RUNS" ]; do
                echo "rate,$SERVER,$CC,$WINDOW,$p,50,$loss,$r,$(fetch "$p" https://srv/5m.bin)" >>"$CSV"
                r=$((r + 1))
            done
            log "rate loss=$loss $p done"
        done
    done
}

exp_page() {
    echo "exp,server,cc,window,proto,rtt_ms,loss_pct,run,object,connects,total_s" >"$CSV"
    i=1
    : >"$DATA/urls-$TAG.txt"
    while [ $i -le 100 ]; do
        printf 'url = "https://srv/obj/%03d.bin"\noutput = "/dev/null"\n' $i >>"$DATA/urls-$TAG.txt"
        i=$((i + 1))
    done
    docker cp "$DATA/urls-$TAG.txt" "$CLI:/urls.txt" >/dev/null
    for loss in ${LOSSES:-0 1 2 5}; do
        netem "$loss" 100
        for p in $(protos); do
            r=1
            while [ $r -le "$RUNS" ]; do
                docker exec "$CLI" curl -sk "$p" $RESOLVE -Z --parallel-max 100 --max-time 900 -K /urls.txt \
                    -w '%{urlnum},%{num_connects},%{time_total}\n' |
                    sed "s/^/page,$SERVER,$CC,$WINDOW,$p,100,$loss,$r,/" >>"$CSV"
                r=$((r + 1))
            done
            log "page loss=$loss $p done"
        done
    done
}

exp_stream() {
    echo "exp,server,cc,window,proto,rtt_ms,loss_pct,run,sent_s,latency_ms,http" >"$CSV"
    docker cp "$HERE/stream.py" "$CLI:/stream.py" >/dev/null
    for loss in ${LOSSES:-0 1 2 5}; do
        netem "$loss" 100
        for p in $(protos); do
            short=h2
            [ "$p" = --http3-only ] && short=h3
            r=1
            while [ $r -le "${STREAM_RUNS:-3}" ]; do
                docker exec "$CLI" python3 /stream.py "$short" https://srv/2k.bin "srv:443:10.$SUB.2.10" 20 60 2>/dev/null |
                    sed "s/^/stream,$SERVER,$CC,$WINDOW,$p,100,$loss,$r,/" >>"$CSV"
                r=$((r + 1))
            done
            log "stream loss=$loss $p done"
        done
    done
}

cpu_usec() { docker exec "$1" sh -c "grep usage_usec /sys/fs/cgroup/cpu.stat | cut -d' ' -f2"; }

exp_fast() {
    echo "exp,server,cc,window,proto,run,http,size,total_s,client_user_s,client_sys_s,server_cpu_ms" >"$CSV"
    for p in $(protos); do
        r=1
        while [ $r -le "$RUNS" ]; do
            s0=$(cpu_usec "$SRV")
            line=$(docker exec "$CLI" /usr/bin/time -f ',%U,%S' curl -sk "$p" $RESOLVE -o /dev/null \
                -w '%{http_version},%{size_download},%{time_total}' https://srv/200m.bin 2>&1 | tr -d '\n')
            s1=$(cpu_usec "$SRV")
            echo "fast,$SERVER,$CC,$WINDOW,$p,$r,$line,$(((s1 - s0) / 1000))" >>"$CSV"
            r=$((r + 1))
        done
        log "fast $p done"
    done
}

exp_check() {
    for p in --http2 --http3-only; do
        docker exec "$RTR" tc qdisc del dev "$TOCLI" root 2>/dev/null || true
        netem 2 50
        echo "$p $(fetch "$p" https://srv/5m.bin)"
        docker exec "$RTR" tc -s qdisc show dev "$TOCLI" | sed -n 2p
    done
}

exp_hold() { sleep "${HOLD:-900}"; }

prepare
start
"exp_$EXP"
log "written $CSV"
