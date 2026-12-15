#!/bin/sh
# tailnet-peer-exporter: how selected tailnet nodes look from the VPS, as
# Prometheus metrics on :9102 (inside ts-infra's netns; scraped by the sibling
# prometheus at 127.0.0.1:9102, job `tailnet-peers`).
#
# Built for the SMS phone (cn-sms-service/phone), whose failure mode is falling
# off the tailnet: these series keep answering while the phone's own exporter
# cannot be scraped. Three sources, all through the docker socket:
#   * headscale nodes list        -> online, last seen (the control plane's view)
#   * tailscale status (ts-infra) -> session active, direct or relayed, the
#                                    peer's public endpoint, bytes, last handshake
#   * tailscale ping (ts-infra)   -> can the VPS actually reach it, how fast,
#                                    directly or through a relay
# NODES is a space-separated list of Headscale node names.
set -u
NODES="${NODES:-oneplus-7t}"
PORT="${PORT:-9102}"

# apk at container start races cold-boot networking (known amun-docker
# gotcha) - retry until the repos are reachable.
until apk add --no-cache jq busybox-extras >/dev/null 2>&1; do
    echo "[tailnet-peer-exporter] apk add failed (network not ready?); retrying in 5s"
    sleep 5
done

mkdir -p /www
: > /www/metrics

# headscale v0.28+ emits snake_case and last_seen as a protobuf {seconds,nanos}
# object; other versions use camelCase and ISO strings. Handle both.
HS_SELECT='
  (if type == "object" then (.nodes // .machines // []) else . end)
  | map(select((.givenName // .given_name // .name // "") as $n | ($nodes | split(" ") | index($n)) != null))
  | .[]
  | (.givenName // .given_name // .name) as $n'
HS_METRICS="$HS_SELECT"'
  | ((.lastSeen // .last_seen // 0)
     | if type == "object" then (.seconds // 0)
       elif type == "string" then (sub("\\.[0-9]+"; "") | (try fromdateiso8601 catch 0))
       else . end) as $ls
  | "tailnet_node_online{node=\"\($n)\"} \(if .online then 1 else 0 end)",
    "tailnet_node_last_seen_timestamp_seconds{node=\"\($n)\"} \($ls)"'
HS_ADDRESSES="$HS_SELECT"'
  | "\($n) \((.ipAddresses // .ip_addresses // [])[0] // "")"'

TS_METRICS='
  (.Peer // {}) | to_entries | map(.value)
  | map(select(((.DNSName // "") | split(".")[0]) as $n | ($nodes | split(" ") | index($n)) != null))
  | .[]
  | ((.DNSName // "") | split(".")[0]) as $n
  | ((.LastHandshake // "")
     | if . == "" or startswith("0001") then 0
       else (sub("\\.[0-9]+"; "") | (try fromdateiso8601 catch 0)) end) as $hs
  | ((.CurAddr // "") | sub(":[0-9]+$"; "")) as $endpoint
  | "tailnet_peer_active{node=\"\($n)\"} \(if .Active then 1 else 0 end)",
    "tailnet_peer_direct{node=\"\($n)\"} \(if $endpoint != "" then 1 else 0 end)",
    (if $endpoint != "" then "tailnet_peer_endpoint_info{node=\"\($n)\",endpoint=\"\($endpoint)\"} 1" else empty end),
    (if (.Relay // "") != "" then "tailnet_peer_relay_info{node=\"\($n)\",relay=\"\(.Relay)\"} 1" else empty end),
    "tailnet_peer_receive_bytes_total{node=\"\($n)\"} \(.RxBytes // 0)",
    "tailnet_peer_transmit_bytes_total{node=\"\($n)\"} \(.TxBytes // 0)",
    "tailnet_peer_last_handshake_timestamp_seconds{node=\"\($n)\"} \($hs)"'

header() {
    cat <<'EOF'
# HELP tailnet_node_online 1 when Headscale reports the node online.
# TYPE tailnet_node_online gauge
# HELP tailnet_node_last_seen_timestamp_seconds Unix time Headscale last saw the node.
# TYPE tailnet_node_last_seen_timestamp_seconds gauge
# HELP tailnet_peer_active 1 when the VPS node has a live WireGuard session with the peer.
# TYPE tailnet_peer_active gauge
# HELP tailnet_peer_direct 1 when that session goes straight to the peer, 0 when it is relayed or idle.
# TYPE tailnet_peer_direct gauge
# HELP tailnet_peer_endpoint_info The peer's public address as the VPS sees it (always 1).
# TYPE tailnet_peer_endpoint_info gauge
# HELP tailnet_peer_relay_info The peer's home relay region (always 1).
# TYPE tailnet_peer_relay_info gauge
# HELP tailnet_peer_receive_bytes_total Bytes received from the peer by the VPS node.
# TYPE tailnet_peer_receive_bytes_total counter
# HELP tailnet_peer_transmit_bytes_total Bytes sent to the peer by the VPS node.
# TYPE tailnet_peer_transmit_bytes_total counter
# HELP tailnet_peer_last_handshake_timestamp_seconds Unix time of the last WireGuard handshake with the peer.
# TYPE tailnet_peer_last_handshake_timestamp_seconds gauge
# HELP tailnet_peer_ping_success 1 when the peer answered a tailscale ping from the VPS node.
# TYPE tailnet_peer_ping_success gauge
# HELP tailnet_peer_ping_seconds Round-trip time of that ping.
# TYPE tailnet_peer_ping_seconds gauge
# HELP tailnet_peer_ping_direct 1 when the ping went straight to the peer, 0 through a relay.
# TYPE tailnet_peer_ping_direct gauge
# HELP tailnet_peer_exporter_scrape_ok 1 when Headscale and the ts-infra node could both be queried.
# TYPE tailnet_peer_exporter_scrape_ok gauge
EOF
}

ping_metrics() {  # ping_metrics <node> <ip>
    line="$(docker exec cloudnet-ts-infra-1 tailscale ping --c 1 --timeout 5s "$2" 2>/dev/null | grep -m1 '^pong' || true)"
    if [ -z "$line" ]; then
        echo "tailnet_peer_ping_success{node=\"$1\"} 0"
        return
    fi
    ms="$(echo "$line" | sed -n 's/.* in \([0-9.]*\)ms.*/\1/p')"
    via="$(echo "$line" | sed -n 's/.* via \(.*\) in .*/\1/p')"
    direct=1
    case "$via" in DERP*) direct=0 ;; esac
    echo "tailnet_peer_ping_success{node=\"$1\"} 1"
    [ -n "$ms" ] && echo "tailnet_peer_ping_seconds{node=\"$1\"} $(awk "BEGIN{printf \"%.4f\", $ms/1000}")"
    echo "tailnet_peer_ping_direct{node=\"$1\"} $direct"
}

poll() {
    while true; do
        HS="$(docker exec cloudnet-headscale-1 headscale nodes list -o json 2>/dev/null)" || HS=""
        TS="$(docker exec cloudnet-ts-infra-1 tailscale status --json 2>/dev/null)" || TS=""
        {
            header
            if [ -n "$HS" ] && [ -n "$TS" ]; then
                echo "$HS" | jq -r --arg nodes "$NODES" "$HS_METRICS" 2>/dev/null || true
                echo "$TS" | jq -r --arg nodes "$NODES" "$TS_METRICS" 2>/dev/null || true
                echo "$HS" | jq -r --arg nodes "$NODES" "$HS_ADDRESSES" 2>/dev/null | while read -r node ip; do
                    [ -n "$ip" ] && ping_metrics "$node" "$ip"
                done
                echo "tailnet_peer_exporter_scrape_ok 1"
            else
                echo "tailnet_peer_exporter_scrape_ok 0"
            fi
        } > /www/metrics.new && mv /www/metrics.new /www/metrics
        sleep 30
    done
}

poll &
echo "[tailnet-peer-exporter] serving :${PORT}/metrics for: ${NODES}"
exec busybox-extras httpd -f -p "$PORT" -h /www
