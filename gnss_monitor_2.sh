#!/bin/bash
set -u
export TZ=UTC LC_ALL=C
MAIN_IP=192.168.39.15
SUB_IP=192.168.39.18
IFACE=eth0
ROOT=/var/log/gnss_monitor
MAX_BYTES=3000000000
MIN_FREE=2000000000
SESSION_SECONDS=3600
umask 027
mkdir -p "$ROOT" || exit 1
for cmd in ping tcpdump ip ethtool ss journalctl free df du flock find sort awk; do
  command -v "$cmd" >/dev/null || { echo "Missing: $cmd" >&2; exit 1; }
done
exec 9>/run/gnss-monitor.lock
flock -n 9 || exit 1
PIDS=()
DIR=''
cleanup() {
  if ((${#PIDS[@]})); then
    kill "${PIDS[@]}" 2>/dev/null || :
    wait "${PIDS[@]}" 2>/dev/null || :
  fi
  PIDS=()
  if [[ -n "$DIR" ]]; then
    ip -s link show "$IFACE" > "$DIR/ip_end.log" 2>&1
    ethtool -S "$IFACE" > "$DIR/ethtool_end.log" 2>&1
    date -Ins > "$DIR/end_time.log"
  fi
}
trap cleanup EXIT
trap 'exit 0' INT TERM
# Only remove timestamp-named session directories, never the active session.
prune() {
  local d used
  local -a dirs=()
  while IFS= read -r d; do dirs+=("$d"); done < <(find "$ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | grep -E '^[0-9]{8}_[0-9]{6}(_[A-Za-z0-9]+)?$' | sort)
  for d in "${dirs[@]}"; do
    [[ "$ROOT/$d" == "$DIR" ]] && continue
    if [[ -n $(find "$ROOT/$d" -maxdepth 0 -mmin +10080 -print) ]]; then
      rm -rf -- "$ROOT/$d" || return 1
      echo "Expired session removed: $d"
    fi
  done
  used=$(du -s -B1 "$ROOT" | awk '{print $1}')
  [[ "$used" =~ ^[0-9]+$ ]] || return 1
  for d in "${dirs[@]}"; do
    ((used < MAX_BYTES)) && break
    [[ "$ROOT/$d" == "$DIR" || ! -d "$ROOT/$d" ]] && continue
    rm -rf -- "$ROOT/$d" || return 1
    echo "Old session removed: $d"
    used=$(du -s -B1 "$ROOT" | awk '{print $1}')
    [[ "$used" =~ ^[0-9]+$ ]] || return 1
  done
  ((used < MAX_BYTES)) || return 1
}
space_ok() {
  local avail
  avail=$(df -B1 --output=avail "$ROOT" | tail -n 1 | tr -d ' ')
  [[ "$avail" =~ ^[0-9]+$ ]] && ((avail >= MIN_FREE))
}
while true; do
  space_ok || { echo 'Low disk space: monitoring stopped'; exit 0; }
  prune || { echo 'Log capacity check failed: monitoring stopped'; exit 0; }
  DIR=$(mktemp -d "$ROOT/$(date +%Y%m%d_%H%M%S)_XXXXXX") || exit 1
  chmod 750 "$DIR"
  echo "Log directory: $DIR"
  date -Ins > "$DIR/start_time.log"
  ip -s link show "$IFACE" > "$DIR/ip_start.log" 2>&1
  ethtool "$IFACE" > "$DIR/ethtool_link.log" 2>&1
  ethtool -S "$IFACE" > "$DIR/ethtool_start.log" 2>&1
  ping -I "$IFACE" -n -D -O -i 0.2 "$MAIN_IP" > "$DIR/ping_main.log" 2>&1 & PIDS+=($!)
  ping -I "$IFACE" -n -D -O -i 0.2 "$SUB_IP" > "$DIR/ping_sub.log" 2>&1 & PIDS+=($!)
  tcpdump -i "$IFACE" -p -nn -s 0 -U -C 20 -W 50 -Z root -w "$DIR/gnss.pcap" "arp or ((host $MAIN_IP or host $SUB_IP) and (tcp port 8620 or tcp port 8621 or icmp))" > "$DIR/tcpdump.log" 2>&1 & PIDS+=($!)
  (
    while true; do
      date -Ins
      ip -s link show "$IFACE"
      sleep 1
    done
  ) > "$DIR/lan_stats.log" 2>&1 & PIDS+=($!)
  (
    while true; do
      date -Ins
      ss -tinm '( sport = :8620 or sport = :8621 or dport = :8620 or dport = :8621 )'
      sleep 1
    done
  ) > "$DIR/tcp_socket.log" 2>&1 & PIDS+=($!)
  (
    while true; do
      date -Ins
      ethtool -S "$IFACE"
      sleep 5
    done
  ) > "$DIR/ethtool_periodic.log" 2>&1 & PIDS+=($!)
  (
    while true; do
      date -Ins
      ip route get "$MAIN_IP"
      ip route get "$SUB_IP"
      ip neigh show
      sleep 5
    done
  ) > "$DIR/network_route.log" 2>&1 & PIDS+=($!)
  (
    while true; do
      date -Ins
      grep '^cpu ' /proc/stat
      cat /proc/loadavg
      free -b
      sleep 5
    done
  ) > "$DIR/system_load.log" 2>&1 & PIDS+=($!)
  journalctl -k -f -n 0 -o short-iso-precise > "$DIR/kernel.log" 2>&1 & PIDS+=($!)
  start=$SECONDS
  next_check=$((SECONDS+60))
  while ((SECONDS-start < SESSION_SECONDS)); do
    for pid in "${PIDS[@]}"; do
      kill -0 "$pid" 2>/dev/null || { echo "Worker exited: $pid ($DIR)" >&2; exit 1; }
    done
    if ((SECONDS >= next_check)); then
      space_ok || { echo 'Low disk space: monitoring stopped'; exit 0; }
      prune || { echo 'Log capacity check failed: monitoring stopped'; exit 0; }
      next_check=$((SECONDS+60))
    fi
    sleep 1
  done
  cleanup
  DIR=''
done
