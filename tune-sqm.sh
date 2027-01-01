#!/bin/sh
# ============================================================
# Find the best SQM and flow offloading settings for this connection
# ============================================================
#
# Run on a COMPUTER wired to the router, not on the router.
# It loads the link, changes SQM and flow offloading over SSH and
# measures the added latency. It saves nothing: it prints the commands.
#
# Needs: Linux with ssh, curl and ping; SQM already set up on the router.
#
# Usage:
#   sh tune-sqm.sh
#
# Optional:
#   ROUTER=192.168.1.1
#   MAX_UP_MS=5      (highest accepted added latency, upload)
#   MAX_DOWN_MS=10   (same for download; higher, because shaping the
#                     download can cost a lot of speed on a slow CPU)
#   PING_HOST=1.1.1.1
#   DOWN_URL=        (default: Cloudflare; any large file works)
#   UP_URL=          (default: Cloudflare; must accept a 25 MB POST)
#   IPERF_SERVER=    (use iperf3 instead of curl: 'auto' finds a near public
#                     server; or host, host:port, host:first-last)
#   LOAD_SECONDS=10  (length of each measurement)
#   RETRY_SECONDS=60 (wait after the test server refuses a request)
#
# ============================================================

set -eu
export LC_ALL=C

ROUTER="${ROUTER:-192.168.1.1}"
MAX_UP_MS="${MAX_UP_MS:-5}"
MAX_DOWN_MS="${MAX_DOWN_MS:-10}"
PING_HOST="${PING_HOST:-1.1.1.1}"
DOWN_URL="${DOWN_URL:-https://speed.cloudflare.com/__down?bytes=25000000}"
UP_URL="${UP_URL:-https://speed.cloudflare.com/__up}"
IPERF_SERVER="${IPERF_SERVER:-}"
LOAD_SECONDS="${LOAD_SECONDS:-10}"
RETRY_SECONDS="${RETRY_SECONDS:-60}"

STREAMS=8
# First queue, whatever its name: setup-router-home-iot-xbox.sh calls it 'wan'.
QUEUE='sqm.@queue[0]'

SERVER_LIST_URL="https://export.iperf3serverlist.net/listed_iperf3_servers.json"

# use_server <host[:port[-port]]>
use_server() {
    IPERF_HOST="${1%%:*}"
    case "$1" in *:*) ports="${1#*:}" ;; *) ports=5201 ;; esac
    FIRST_PORT="${ports%-*}"
    LAST_PORT="${ports#*-}"
    PORT="$FIRST_PORT"
}
use_server "$IPERF_SERVER"

# A setting is "<upload>/<download>" in kbit/s, or "off" for no SQM. The
# suffix "+sw" or "+hw" adds software or hardware flow offloading.
FW='firewall.@defaults[0]'

TMP="$(mktemp -d)"
RESULTS="$TMP/results"
CHANGED=0
FW_CHANGED=0

die() {
    echo "ERROR: $*" >&2
    exit 1
}

# One shared connection, so a password is asked only once.
router() {
    ssh -n -o ConnectTimeout=10 -o ControlMaster=auto -o ControlPersist=60 \
        -o ControlPath="$TMP/ssh" "root@$ROUTER" "$@"
}

on_exit() {
    rc=$?
    trap - EXIT
    trap '' INT TERM HUP
    if [ "$CHANGED" = "1" ]; then
        echo ""
        restore="uci revert sqm && /etc/init.d/sqm restart"
        [ "$FW_CHANGED" = "0" ] || restore="uci revert firewall && /etc/init.d/firewall reload && $restore"
        if router "$restore" >/dev/null 2>&1; then
            echo "Saved settings restored on the router."
        else
            echo "WARNING: could not restore the settings. Reboot the router, or run on it:" >&2
            echo "  $restore" >&2
        fi
    fi
    wait
    ssh -O exit -o ControlPath="$TMP/ssh" "root@$ROUTER" >/dev/null 2>&1 || true
    rm -rf "$TMP"
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT TERM HUP

# offload_state: none, sw or hw, as active in the kernel.
offload_state() {
    tables="$(router "nft list flowtables inet")" || die "Lost the connection to the router."
    case "$tables" in
        *"flags offload"*) echo hw ;;
        *"flowtable "*) echo sw ;;
        *) echo none ;;
    esac
}

# apply <setting>. Never committed. Fails if the router lacks the offloading.
apply() {
    rates="${1%+*}"
    case "$1" in *+*) offload="${1#*+}" ;; *) offload=none ;; esac

    if [ "$offload" != "$OFFLOAD" ]; then
        CHANGED=1; FW_CHANGED=1
        case "$offload" in none) sw=0; hw=0 ;; sw) sw=1; hw=0 ;; *) sw=1; hw=1 ;; esac
        router "uci set $FW.flow_offloading=$sw; uci set $FW.flow_offloading_hw=$hw; /etc/init.d/firewall reload" >/dev/null 2>&1 || true
        OFFLOAD="$(offload_state)"
        # fw4 falls back to software when the hardware cannot do it.
        [ "$offload" = "$OFFLOAD" ] || return 1
    fi

    CHANGED=1
    if [ "$rates" = "off" ]; then
        router "uci set $QUEUE.enabled=0; /etc/init.d/sqm restart" >/dev/null 2>&1 || true
    else
        router "uci set $QUEUE.enabled=1; uci set $QUEUE.upload=${rates%/*}; uci set $QUEUE.download=${rates#*/}; /etc/init.d/sqm restart" >/dev/null 2>&1 || true
    fi
    # The sqm exit code is unreliable, so check the queues themselves.
    queues="$(router "tc qdisc show")" || die "Lost the connection to the router."
    got_up=no; got_down=no
    case "$queues" in *"cake "*" dev $WAN root"*) got_up=yes ;; esac
    case "$queues" in *"cake "*" dev ifb4"*) got_down=yes ;; esac
    want_up=yes; want_down=yes
    case "$rates" in off | 0/*) want_up=no ;; esac
    case "$rates" in off | */0) want_down=no ;; esac
    [ "$got_up/$got_down" = "$want_up/$want_down" ] ||
        die "SQM did not apply '$rates' on $WAN. Check 'logread | grep SQM' on the router."
}

# load <up|down>: one stream, repeated until the time is over.
load() {
    end=$(($(date +%s) + LOAD_SECONDS))
    while :; do
        left=$((end - $(date +%s)))
        [ "$left" -ge 1 ] || left=1
        rc=0
        if [ "$1" = "up" ]; then
            curl -sf --max-time "$left" -o /dev/null -X POST -T "$TMP/zeros" "$UP_URL" || rc=$?
        else
            curl -sf --max-time "$left" -o /dev/null "$DOWN_URL" || rc=$?
        fi
        # 28 = our own time limit.
        case "$rc" in 0 | 28) ;; *) echo "$rc" >> "$TMP/refused"; return 0 ;; esac
        [ "$(date +%s)" -lt "$end" ] || return 0
    done
}

# iperf_load <up|down>: all streams in one iperf3 test.
iperf_load() {
    case "$1" in up) reverse="" ;; *) reverse="-R" ;; esac
    # shellcheck disable=SC2086 # empty means no argument
    iperf3 -c "$IPERF_HOST" -p "$PORT" -P "$STREAMS" -t "$LOAD_SECONDS" --connect-timeout 5000 $reverse \
        > "$TMP/iperf" 2>&1 || grep -i 'error' "$TMP/iperf" > "$TMP/refused" || echo "iperf3 failed" > "$TMP/refused"
}

# ping_server <host>: median latency in ms, empty without an answer.
ping_server() {
    ping -n -c 3 -w 3 "$1" 2>/dev/null | ping_times | median
}

# probe <up|down>: kbit/s in a 2 s test, 0 if it fails. Tries up to 5 ports.
probe() {
    case "$1" in up) reverse="" ;; *) reverse="-R" ;; esac
    tries=5
    PORT="$FIRST_PORT"
    while [ "$tries" -gt 0 ] && [ "$PORT" -le "$LAST_PORT" ]; do
        # shellcheck disable=SC2086 # empty means no argument
        iperf3 -c "$IPERF_HOST" -p "$PORT" -P "$STREAMS" -t 2 -f k --connect-timeout 3000 $reverse > "$TMP/probe" 2>&1 || true
        grep -qi busy "$TMP/probe" || break
        PORT=$((PORT + 1)); tries=$((tries - 1))
    done
    awk '/SUM.*receiver/ {for (i=2; i<=NF; i++) if ($i=="Kbits/sec") v=$(i-1)} END{printf "%d", v}' "$TMP/probe"
}

# Ping every listed server, then speed-test the 5 nearest: a near server
# can still be slow, refuse connections or block one direction.
find_server() {
    echo "Looking for a near iperf3 server..."
    # The list is untrusted: keep only plain host names and port numbers.
    curl -sf --max-time 20 "$SERVER_LIST_URL" | tr -d '\n' | tr '}' '\n' | grep -e '"OPTIONS":[^,]*-R' |
        sed -n 's/.*"IP\/HOST": *"\([A-Za-z0-9][A-Za-z0-9.-]*\)".*"PORT": *"\([0-9][0-9]*\(-[0-9][0-9]*\)\{0,1\}\)".*/\1:\2/p' \
        > "$TMP/servers" || true
    [ -s "$TMP/servers" ] || die "Could not read the server list. Set IPERF_SERVER=<host>:<port>, or unset it to use Cloudflare."

    n=0
    : > "$TMP/latency"
    while read -r server; do
        { ms="$(ping_server "${server%%:*}")"; [ -z "$ms" ] || echo "$ms $server" >> "$TMP/latency"; } </dev/null &
        n=$((n + 1))
        [ $((n % 40)) -ne 0 ] || wait
    done < "$TMP/servers"
    wait
    sort -n "$TMP/latency" | head -n 5 > "$TMP/near"

    : > "$TMP/probed"
    while read -r ms server; do
        use_server "$server"
        echo "$server $ms $(probe up </dev/null) $(probe down </dev/null)" | tee -a "$TMP/probed" |
            awk '{printf "  %-45s %6.1f ms  up %7d  down %7d kbit/s\n", $1, $2, $3, $4}'
    done < "$TMP/near"

    # Best in its weaker direction, relative to the fastest server.
    server="$(awk '{s[NR]=$1; u[NR]=$3; d[NR]=$4; if ($3>mu) mu=$3; if ($4>md) md=$4}
        END{for (i=1; i<=NR; i++) if (u[i]>0 && d[i]>0) {
            a=u[i]/mu; b=d[i]/md; if (b<a) a=b; if (a>best) {best=a; pick=s[i]}} print pick}' "$TMP/probed")"
    [ -n "$server" ] || die "None of the 5 nearest servers works. Set IPERF_SERVER=<host>:<port>, or unset it to use Cloudflare."
    use_server "$server"
}

# Per-core CPU time of the router, once per second.
SAMPLER='n=0
while [ $n -le SECONDS ]; do
    grep "^cpu[0-9]" /proc/stat
    sleep 1; n=$((n + 1))
done'

# Byte counters of this computer, once per second. The router's own counters
# miss offloaded packets.
sample_bytes() {
    n=0
    while [ "$n" -le "$LOAD_SECONDS" ]; do
        now="$(date +%s.%N)"
        ip -s link show dev "$NIC" | awk -v t="$now" '
            /RX:/ {getline; rx=$1} /TX:/ {getline; tx=$1} END{print t, rx, tx}'
        sleep 1; n=$((n + 1))
    done
}

ping_times() {
    sed -n 's/.*time[=<]\([0-9.]*\).*/\1/p'
}

median() {
    sort -n | awk '{v[NR]=$1} END{if (NR) print (NR%2 ? v[(NR+1)/2] : (v[NR/2]+v[NR/2+1])/2)}'
}

# measure <up|down>: sets RATE (kbit/s), ADDED (ms) and CPU (busiest core, %).
measure() {
    attempt=1
    while :; do
        : > "$TMP/refused"
        idle="$(ping -n -c 10 -i 0.2 "$PING_HOST" 2>/dev/null | ping_times | median)"
        [ -n "$idle" ] || die "No ping answer from $PING_HOST."

        router "$(printf '%s' "$SAMPLER" | sed "s/SECONDS/$LOAD_SECONDS/")" > "$TMP/cpu" &
        sample_bytes > "$TMP/bytes" &
        if [ -n "$IPERF_SERVER" ]; then
            iperf_load "$1" &
        else
            i=0
            while [ "$i" -lt "$STREAMS" ]; do
                load "$1" &
                i=$((i + 1))
            done
        fi
        ping -n -c "$((LOAD_SECONDS * 5))" -i 0.2 "$PING_HOST" > "$TMP/ping" 2>/dev/null || true
        wait
        [ -s "$TMP/refused" ] || break
        if [ "$PORT" -lt "$LAST_PORT" ] && grep -qi busy "$TMP/refused"; then
            PORT=$((PORT + 1))
            echo "  Server busy. Trying port $PORT..."
            continue
        fi
        PORT="$FIRST_PORT"
        [ -z "$IPERF_SERVER" ] || sed 's/^/  /' "$TMP/refused"
        [ "$attempt" -lt 3 ] || die "The test server keeps refusing requests. Try again in an hour, or use another server (DOWN_URL / UP_URL or IPERF_SERVER)."
        echo "  Test server refused a request. Waiting ${RETRY_SECONDS}s..."
        sleep "$RETRY_SECONDS"
        attempt=$((attempt + 1))
    done

    ADDED="$(ping_times < "$TMP/ping" | awk -v idle="$idle" \
        '{s+=$1} END{if (NR) {d=s/NR-idle; printf "%.1f", (d>0 ? d : 0)}}')"
    [ -n "$ADDED" ] || die "All pings to $PING_HOST were lost under load."

    # Skip the first 3 samples: TCP is still speeding up.
    RATE="$(awk -v col="$([ "$1" = up ] && echo 3 || echo 2)" '
        NR==4 {t0=$1; b0=$col} {t=$1; b=$col}
        END{if (NR>4 && t>t0 && b>b0) printf "%d", (b-b0)*8/(t-t0)/1000}' "$TMP/bytes")"
    [ -n "$RATE" ] || die "No traffic seen on $NIC during the test."
    CPU="$(awk '
        { total=0; for (i=2; i<=9; i++) total+=$i
          idle=$5+$6
          if (($1 in pt) && total>pt[$1]) {
              busy=100*(1-(idle-pi[$1])/(total-pt[$1])); if (busy>max) max=busy }
          pt[$1]=total; pi[$1]=idle }
        END{printf "%d", max}' "$TMP/cpu")"
}

# test_setting <phase> <setting> <up|down>
test_setting() {
    apply "$2" || die "The router did not apply the offloading of '$2'."
    measure "$3"
    echo "$1 $2 $3 $RATE $ADDED $CPU" >> "$RESULTS"
    printf '  %-9s %-18s %-5s %7d kbit/s  +%5.1f ms  CPU %3d%%\n' "$1" "$2" "$3" "$RATE" "$ADDED" "$CPU"
}

# result <phase> <setting> <up|down> <4=rate | 5=added latency>: median of the runs
result() {
    awk -v p="$1" -v s="$2" -v d="$3" -v c="$4" '$1==p && $2==s && $3==d {print $c}' "$RESULTS" | median
}

# calc <awk condition>
calc() {
    awk "BEGIN{exit !($1)}"
}

percent() {
    awk -v b="$1" -v p="$2" 'BEGIN{printf "%d", int(b*p/100/100+0.5)*100}'
}

# best <phase> <up|down> <limit> <settings...>: fastest one within the
# latency limit. Without any, the one with the lowest latency.
best() {
    phase="$1"; dir="$2"; limit="$3"; shift 3
    for s in "$@"; do
        echo "$s $(result "$phase" "$s" "$dir" 4) $(result "$phase" "$s" "$dir" 5)"
    done | awk -v l="$limit" '
        $3<=l && (!ok || $2>rate) {ok=1; rate=$2; pick=$1}
        !ok && (low=="" || $3+0<low) {low=$3+0; pick=$1}
        END{print pick}'
}

# within_limits <phase> <setting>
within_limits() {
    calc "$(result "$1" "$2" up 5) <= $MAX_UP_MS && $(result "$1" "$2" down 5) <= $MAX_DOWN_MS"
}

# better <phase> <new> <old>: within the limits, and the old one is not or the
# new one is over 2% faster (the noise between runs) one way and not slower
# the other way.
better() {
    within_limits "$1" "$2" || return 1
    within_limits "$1" "$3" || return 0
    nu="$(result "$1" "$2" up 4)"; nd="$(result "$1" "$2" down 4)"
    ou="$(result "$1" "$3" up 4)"; od="$(result "$1" "$3" down 4)"
    calc "($nu > $ou*1.02 || $nd > $od*1.02) && $nu > $ou*0.98 && $nd > $od*0.98"
}

# ------------------------------------------------------------
# Pre-flight
# ------------------------------------------------------------

for c in ssh curl ping awk ip; do
    command -v "$c" >/dev/null 2>&1 || die "$c not found."
done

if [ -n "$IPERF_SERVER" ]; then
    command -v iperf3 >/dev/null 2>&1 || die "iperf3 not found."
    case "$FIRST_PORT$LAST_PORT" in *[!0-9]* | '') die "IPERF_SERVER must be host, host:port or host:first-last." ;; esac
fi

route="$(ip route get "$PING_HOST" 2>/dev/null || true)"
case "$route" in
    *"via $ROUTER "*) ;;
    *) die "Internet traffic from this computer does not go through $ROUTER. Set ROUTER, or turn off the VPN." ;;
esac
NIC="$(echo "$route" | sed -n 's/.* dev \([^ ]*\).*/\1/p')"
[ ! -e "/sys/class/net/$NIC/wireless" ] ||
    die "This computer uses Wi-Fi ($NIC), which adds its own latency. Use a cable."

WAN="$(router "uci -q get $QUEUE.interface")" ||
    die "No SQM queue on $ROUTER, or no SSH access. Run setup-router-home-iot-xbox.sh first."
for config in sqm firewall; do
    [ -z "$(router "uci changes $config")" ] ||
        die "The router has unsaved $config changes. Save them (uci commit $config) or discard them (uci revert $config) first."
done

CURRENT="$(router "u=\$(uci -q get $QUEUE.upload); d=\$(uci -q get $QUEUE.download); echo \${u:-0}/\${d:-0}")"
[ "$(router "uci -q get $QUEUE.enabled")" = "1" ] || CURRENT=off
OFFLOAD="$(offload_state)"
SAVED_OFFLOAD="$OFFLOAD"
[ "$OFFLOAD" = "none" ] || CURRENT="$CURRENT+$OFFLOAD"

echo "Router $ROUTER, SQM on $WAN, current setting: $CURRENT (upload/download kbit/s)"
echo ""
echo "This takes about 20 minutes. It slows the network for everybody and, on a"
echo "1 Gbps link, transfers about 30 GB. Pause other downloads and streams first."
printf 'Continue? [y/N] '
read -r answer || answer=""
case "$answer" in y | Y) ;; *) die "Cancelled. Nothing was changed." ;; esac

if [ -n "$IPERF_SERVER" ]; then
    echo ""
    [ "$IPERF_SERVER" != "auto" ] || find_server
    latency="$(ping_server "$IPERF_HOST")"
    echo "Using iperf3 server $IPERF_HOST:$FIRST_PORT-$LAST_PORT, latency ${latency:-unknown} ms"
    if [ -n "$latency" ] && calc "$latency > 80"; then
        echo "WARNING: this server is far away. It may not reach full speed in $LOAD_SECONDS s."
    fi
fi

head -c 25000000 /dev/zero > "$TMP/zeros"

# ------------------------------------------------------------
# Measurements
# ------------------------------------------------------------

echo ""
echo "[1/5] Baseline without SQM"
for _ in 1 2 3 4 5; do
    test_setting baseline off up
    test_setting baseline off down
done
base_up="$(result baseline off up 4)"
base_down="$(result baseline off down 4)"

# Settings are interleaved, so that a slow moment does not hit only one.
echo ""
echo "[2/5] Upload rates"
set --
for p in 88 90 92 95 97; do set -- "$@" "$(percent "$base_up" "$p")/0"; done
for _ in 1 2 3; do
    for s in "$@"; do test_setting upload "$s" up; done
done
up="$(best upload up "$MAX_UP_MS" "$@")"
up="${up%/*}"

echo ""
echo "[3/5] Download rates"
down=0
if calc "$(result baseline off down 5) <= $MAX_DOWN_MS"; then
    echo "  Skipped: without shaping, the download adds at most $MAX_DOWN_MS ms."
else
    set -- "$up/0"
    for p in 40 60 85; do set -- "$@" "$up/$(percent "$base_down" "$p")"; done
    for _ in 1 2 3; do
        for s in "$@"; do test_setting download "$s" down; done
    done
    down="$(best download down "$MAX_DOWN_MS" "$@")"
    down="${down#*/}"
fi
NEW="$up/$down"

echo ""
echo "[4/5] Flow offloading"
set -- "$NEW" "$NEW+sw" "off+hw"
# Offloading may let a slow CPU shape a faster download.
fast="$up/$(percent "$base_down" 85)+sw"
[ "$down" = "0" ] || [ "$fast" = "$NEW+sw" ] || set -- "$@" "$fast"
supported=""
for s in "$@"; do
    if apply "$s"; then
        supported="$supported $s"
    else
        echo "  $s: not supported by this router, skipped."
    fi
done
for _ in 1 2 3; do
    for s in $supported; do
        test_setting offload "$s" up
        test_setting offload "$s" down
    done
done
for s in $supported; do
    if better offload "$s" "$NEW"; then NEW="$s"; fi
done

echo ""
echo "[5/5] Best found ($NEW) against the current setting ($CURRENT)"
set -- "$NEW"
[ "$NEW" = "$CURRENT" ] || set -- "$NEW" "$CURRENT"
for _ in 1 2 3 4 5; do
    for s in "$@"; do
        test_setting final "$s" up
        test_setting final "$s" down
    done
done

# ------------------------------------------------------------
# Result
# ------------------------------------------------------------

summary() {
    printf '  %-9s %-18s %7.0f kbit/s +%5.1f ms  %8.0f kbit/s +%5.1f ms\n' "$1" "$2" \
        "$(result final "$2" up 4)" "$(result final "$2" up 5)" \
        "$(result final "$2" down 4)" "$(result final "$2" down 5)"
}

echo ""
echo "RESULT (median of 5 runs)"
echo "            setting                 upload                  download"
summary best "$NEW"
[ "$NEW" = "$CURRENT" ] || summary current "$CURRENT"
echo ""

if ! within_limits final "$NEW"; then
    echo "No clear winner: the best setting found exceeds the latency limits"
    echo "(upload +$MAX_UP_MS ms, download +$MAX_DOWN_MS ms). Keep the current setting."
elif [ "$NEW" = "$CURRENT" ] || ! better final "$NEW" "$CURRENT"; then
    echo "Keep the current setting: nothing better was found."
else
    rates="${NEW%+*}"
    case "$NEW" in *+*) offload="${NEW#*+}" ;; *) offload=none ;; esac
    if [ "$rates" = "off" ]; then
        vars="SQM_ENABLED=0"
    else
        vars="SQM_UPLOAD=${rates%/*} SQM_DOWNLOAD=${rates#*/}"
    fi
    echo "Recommended: $vars, flow offloading: $offload"
    echo ""
    echo "To save it, run on the router:"
    if [ "$rates" = "off" ]; then
        echo "  uci set '$QUEUE.enabled=0'"
    else
        echo "  uci set '$QUEUE.enabled=1'"
        echo "  uci set '$QUEUE.upload=${rates%/*}'"
        echo "  uci set '$QUEUE.download=${rates#*/}'"
    fi
    echo "  uci commit sqm"
    if [ "$offload" != "$SAVED_OFFLOAD" ]; then
        case "$offload" in none) sw=0; hw=0 ;; sw) sw=1; hw=0 ;; *) sw=1; hw=1 ;; esac
        echo "  uci set '$FW.flow_offloading=$sw'"
        echo "  uci set '$FW.flow_offloading_hw=$hw'"
        echo "  uci commit firewall"
        echo "  /etc/init.d/firewall reload"
    fi
    echo "  /etc/init.d/sqm restart"
    echo ""
    echo "setup-router-home-iot-xbox.sh replaces these values with its defaults."
    echo "When you run it again, pass them: $vars"
    [ "$offload" = "none" ] || echo "It also turns flow offloading off: repeat the firewall commands after it."
fi
