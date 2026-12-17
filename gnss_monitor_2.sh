#!/bin/bash
#
# eth0 で主機・副機の通信を記録する。
# 停止時（SIGTERM / INT）に各セッションを tar.gz して Harvest Files へ送る。
# 電源断で送れなかったセッションは、次の起動で送る。ローカルは残す。
#
set -u
export TZ=UTC LC_ALL=C

MAIN_IP=192.168.39.15
SUB_IP=192.168.39.18
IFACE=eth0
ROOT=/var/log/gnss_monitor
MAX_BYTES=3000000000
MIN_FREE=2000000000
SESSION_SECONDS=3600
DEPLOY_DIR="${GNSS_MONITOR_DEPLOY_DIR:-/opt/gaas-robot}"
ENV_FILE="${DEPLOY_DIR}/.env"
CURL="${GNSS_MONITOR_CURL:-curl}"
HARVEST_BASE_URL="http://harvest-files.soracom.io"
HARVEST_PATH_PREFIX="gaas-1.0"
HARVEST_BUCKET="tmp"
BEAM_TOKEN_ENDPOINT="http://beam.soracom.io:18080/api/soracom/v1/token"
UPLOAD_TIMEOUT_SECONDS="${GNSS_MONITOR_UPLOAD_TIMEOUT:-600}"

ENVIRONMENT=""
ROBOT_ID=""

umask 027
mkdir -p "$ROOT" || exit 1
for cmd in ping tcpdump ip ethtool ss journalctl free df du flock find sort awk tar gzip curl; do
  command -v "$cmd" >/dev/null || { echo "Missing: $cmd" >&2; exit 1; }
done
exec 9>/run/gnss-monitor.lock
flock -n 9 || exit 1
PIDS=()
DIR=''

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >&2
}

error() {
  log "ERROR: $1"
}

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

get_sim_tag() {
  local key=$1
  "${CURL}" -sf "http://metadata.soracom.io/v1/subscriber.tags.${key}" 2>/dev/null || true
}

get_userdata_value() {
  local key=$1
  local userdata
  userdata=$("${CURL}" -sf "http://metadata.soracom.io/v1/userdata" 2>/dev/null) || true
  echo "${userdata}" | sed -n "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p"
}

get_flag() {
  local key=$1
  local value
  value=$(get_sim_tag "${key}")
  if [ -n "${value}" ]; then
    echo "${value}"
    return
  fi
  get_userdata_value "${key}"
}

get_env_value() {
  local key=$1
  [ -f "${ENV_FILE}" ] || return 0
  sed -n "s/^${key}=//p" "${ENV_FILE}" | tail -1
}

get_jwt_claim() {
  local token=$1
  local claim=$2
  local payload pad
  payload=$(echo "${token}" | cut -d. -f2 | tr '_-' '/+')
  pad=$(((4 - ${#payload} % 4) % 4))
  while [ "${pad}" -gt 0 ]; do payload="${payload}="; pad=$((pad - 1)); done
  echo "${payload}" | base64 -d 2>/dev/null \
    | sed -n "s/.*\"${claim}\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p"
}

resolve_environment() {
  ENVIRONMENT=$(get_flag "environment")
  if [ -z "${ENVIRONMENT}" ]; then
    ENVIRONMENT=$(get_env_value "ENVIRONMENT")
  fi
  if [ -z "${ENVIRONMENT}" ]; then
    error "Could not determine environment"
    return 1
  fi
}

resolve_identity() {
  local token imsi
  ROBOT_ID=""
  token=$("${CURL}" -sf -X POST "${BEAM_TOKEN_ENDPOINT}" 2>/dev/null \
    | sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p') || true
  if [ -n "${token}" ]; then
    ROBOT_ID=$(get_jwt_claim "${token}" "sub")
  fi
  if [ -n "${ROBOT_ID}" ]; then
    return 0
  fi
  imsi=$("${CURL}" -sf "http://metadata.soracom.io/v1/subscriber.imsi" 2>/dev/null) || true
  if [ -z "${imsi}" ]; then
    error "Failed to resolve robot identity"
    return 1
  fi
  ROBOT_ID="imsi-${imsi}"
  log "Warning: using fallback robot id ${ROBOT_ID}"
}

upload_archive() {
  local archive_path=$1
  local remote_name=$2
  local remote_path http_code

  remote_path="${HARVEST_PATH_PREFIX}/${ENVIRONMENT}/${HARVEST_BUCKET}/${ROBOT_ID}/${remote_name}"
  log "Uploading: ${archive_path} -> /${remote_path}"

  http_code=$("${CURL}" -s -o /dev/null -w "%{http_code}" -X PUT \
    --max-time "${UPLOAD_TIMEOUT_SECONDS}" \
    -H "Content-Type: application/gzip" \
    --data-binary @"${archive_path}" \
    "${HARVEST_BASE_URL}/${remote_path}") || http_code="000"

  if [ "${http_code}" -ge 200 ] && [ "${http_code}" -lt 300 ]; then
    log "  OK (${http_code})"
    echo "  ./download_robot_logs.sh /${remote_path}"
    return 0
  fi
  error "  FAILED (${http_code})"
  return 1
}

upload_session() {
  local session_dir=$1
  local name archive remote_name

  [ -d "${session_dir}" ] || return 0
  [ -f "${session_dir}/.uploaded" ] && return 0

  name=$(basename "${session_dir}")
  if ! resolve_environment || ! resolve_identity; then
    error "Session kept at ${session_dir}"
    return 1
  fi

  archive=$(mktemp "${TMPDIR:-/tmp}/gnss-monitor-upload.XXXXXX") || return 1
  if ! tar -C "${ROOT}" -czf "${archive}" "${name}"; then
    rm -f "${archive}"
    error "tar failed: ${session_dir}"
    return 1
  fi

  remote_name="gnss_monitor_${name}.tar.gz"
  if upload_archive "${archive}" "${remote_name}"; then
    : > "${session_dir}/.uploaded"
    rm -f "${archive}"
    log "Session kept: ${session_dir}"
    return 0
  fi
  rm -f "${archive}"
  error "Session kept at ${session_dir}"
  return 1
}

pending_sessions() {
  local d
  while IFS= read -r d; do
    [ -d "${ROOT}/${d}" ] || continue
    [ -f "${ROOT}/${d}/.uploaded" ] && continue
    printf '%s\n' "${ROOT}/${d}"
  done < <(find "$ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
    | grep -E '^[0-9]{8}_[0-9]{6}(_[A-Za-z0-9]+)?$' | sort)
}

upload_pending_sessions() {
  local session failed=0
  while IFS= read -r session; do
    [ -n "${session}" ] || continue
    upload_session "${session}" || failed=1
  done < <(pending_sessions)
  return "${failed}"
}

on_exit() {
  cleanup
  upload_pending_sessions || true
}

trap on_exit EXIT
trap 'exit 0' INT TERM

# Only remove uploaded timestamp-named session directories, never the active session.
prune() {
  local d used
  local -a dirs=()
  while IFS= read -r d; do dirs+=("$d"); done < <(find "$ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | grep -E '^[0-9]{8}_[0-9]{6}(_[A-Za-z0-9]+)?$' | sort)
  for d in "${dirs[@]}"; do
    [[ "$ROOT/$d" == "$DIR" ]] && continue
    [[ -f "$ROOT/$d/.uploaded" ]] || continue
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
    [[ -f "$ROOT/$d/.uploaded" ]] || continue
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

upload_pending_sessions || true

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
