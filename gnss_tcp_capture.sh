#!/bin/bash
#
# 主機 192.168.39.15 と副機 192.168.39.18 のパケットを記録し、停止時に Harvest Files へ送る。
#
#   sudo ./gnss_tcp_capture.sh install
#   sudo ./gnss_tcp_capture.sh uninstall
#
# install で systemd に登録する。電源投入のたびに、同じディレクトリの lan_logger.py が記録を始める。
# 停止すると、その回の PCAP を gzip して次のパスへ PUT する。
#   gaas-1.0/{environment}/tmp/{robot_id}/{filename}.gz
# 電源断で送れなかった PCAP は、次の起動で送る。ローカルの PCAP は残す。
#
set -euo pipefail

PRIMARY_IP="192.168.39.15"
SECONDARY_IP="192.168.39.18"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOGGER="${GNSS_LAN_LOGGER:-${SCRIPT_DIR}/lan_logger.py}"
PYTHON="${GNSS_LAN_PYTHON:-python3}"
CURL="${GNSS_LAN_CURL:-curl}"
SYSTEMCTL="${GNSS_LAN_SYSTEMCTL:-systemctl}"
UNIT_NAME="gaas-gnss-tcp-capture.service"
UNIT_PATH="${GNSS_TCP_UNIT_PATH:-/etc/systemd/system/${UNIT_NAME}}"
OUT_ROOT="${GNSS_LAN_OUT_ROOT:-${SCRIPT_DIR}/log}"
SYSFS_NET="${GNSS_LAN_SYSFS_NET:-/sys/class/net}"
ENV_FILE="${GNSS_LAN_DEPLOY_DIR:-/opt/gaas-robot}/.env"
HARVEST_BASE_URL="http://harvest-files.soracom.io"
HARVEST_PATH_PREFIX="gaas-1.0"
HARVEST_BUCKET="tmp"
BEAM_TOKEN_ENDPOINT="http://beam.soracom.io:18080/api/soracom/v1/token"
UPLOAD_TIMEOUT_SECONDS=180

child=0
stop_requested=0
ENVIRONMENT=""
ROBOT_ID=""

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >&2
}

error() {
    log "ERROR: $1"
}

usage() {
    echo "Usage: $0 install|uninstall|run" >&2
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

upload_file() {
    local file_path=$1
    local filename remote_path tmp_gz http_code

    filename="$(basename "${file_path}").gz"
    remote_path="${HARVEST_PATH_PREFIX}/${ENVIRONMENT}/${HARVEST_BUCKET}/${ROBOT_ID}/${filename}"
    tmp_gz=$(mktemp "${TMPDIR:-/tmp}/gnss-tcp-upload.XXXXXX")
    if ! gzip -c "${file_path}" > "${tmp_gz}"; then
        rm -f "${tmp_gz}"
        error "gzip failed: ${file_path}"
        return 1
    fi
    log "Uploading: ${file_path} -> /${remote_path}"
    log "Capture kept: ${file_path}"

    http_code=$("${CURL}" -s -o /dev/null -w "%{http_code}" -X PUT \
        --max-time "${UPLOAD_TIMEOUT_SECONDS}" \
        -H "Content-Type: application/gzip" \
        --data-binary @"${tmp_gz}" \
        "${HARVEST_BASE_URL}/${remote_path}") || http_code="000"
    rm -f "${tmp_gz}"

    if [ "${http_code}" -ge 200 ] && [ "${http_code}" -lt 300 ]; then
        log "  OK (${http_code})"
        echo "  ./download_robot_logs.sh /${remote_path}"
        return 0
    fi
    error "  FAILED (${http_code})"
    return 1
}

mark_uploaded() {
    : > "${1}.uploaded"
}

upload_pcap() {
    local pcap=$1
    local size
    if [ ! -f "${pcap}" ] || [ -f "${pcap}.uploaded" ]; then
        return 0
    fi
    size=$(wc -c < "${pcap}" | tr -d '[:space:]')
    if [ "${size}" -lt 24 ]; then
        return 0
    fi
    if ! resolve_environment || ! resolve_identity; then
        error "PCAP kept at ${pcap}"
        return 1
    fi
    if upload_file "${pcap}"; then
        mark_uploaded "${pcap}"
        return 0
    fi
    error "PCAP kept at ${pcap}"
    return 1
}

upload_these() {
    local failed=0 f
    for f in "$@"; do
        [ -n "${f}" ] || continue
        upload_pcap "${f}" || failed=1
    done
    return "${failed}"
}

pending_pcaps() {
    local f
    shopt -s nullglob
    for f in "${OUT_ROOT}"/*.pcap "${OUT_ROOT}"/*/*.pcap; do
        if [ -f "${f}" ] && [ ! -f "${f}.uploaded" ]; then
            printf '%s\n' "${f}"
        fi
    done
}

upload_pending_pcaps() {
    local pcap failed=0
    while IFS= read -r pcap; do
        [ -n "${pcap}" ] || continue
        upload_pcap "${pcap}" || failed=1
    done < <(pending_pcaps)
    return "${failed}"
}

# USB 接続の LAN が 1 つだけならその名前を返す。0 は未接続、2 は複数。
detect_iface() {
    local path name target
    local found=()
    if [ ! -d "${SYSFS_NET}" ]; then
        return 1
    fi
    for path in "${SYSFS_NET}"/*; do
        [ -e "${path}" ] || continue
        name="$(basename "${path}")"
        case "${name}" in
            lo|eth0|usb0|wlan0|can*|docker*|br-*|veth*|tailscale*|zt*) continue ;;
        esac
        [ -e "${path}/device" ] || continue
        target="$(readlink -f "${path}/device" 2>/dev/null || true)"
        case "${target}" in
            */usb[0-9]*/*) found+=("${name}") ;;
        esac
    done
    if [ "${#found[@]}" -eq 1 ]; then
        printf '%s\n' "${found[0]}"
        return 0
    fi
    if [ "${#found[@]}" -gt 1 ]; then
        error "Multiple USB-LAN interfaces: ${found[*]}. Pass -i IFACE."
        return 2
    fi
    return 1
}

on_stop() {
    stop_requested=1
    if [ "${child}" -ne 0 ]; then
        kill -TERM "${child}" 2>/dev/null || true
        wait "${child}" 2>/dev/null || true
        child=0
    fi
}

wait_for_iface() {
    local iface_name=$1
    local announced=0 rc
    if [ -n "${iface_name}" ]; then
        printf '%s\n' "${iface_name}"
        return 0
    fi
    while [ "${stop_requested}" -eq 0 ]; do
        set +e
        iface_name=$(detect_iface)
        rc=$?
        set -e
        if [ "${rc}" -eq 0 ]; then
            printf '%s\n' "${iface_name}"
            return 0
        fi
        if [ "${rc}" -eq 2 ]; then
            return 2
        fi
        if [ "${announced}" -eq 0 ]; then
            log "Waiting until a USB-LAN interface is up"
            announced=1
        fi
        sleep 2
    done
    return 1
}

run_capture() {
    local iface_name=$1
    local run_dir status iface rc
    local new_pcaps=()
    mkdir -p "${OUT_ROOT}"
    trap on_stop TERM INT
    upload_pending_pcaps || true
    set +e
    iface=$(wait_for_iface "${iface_name}")
    rc=$?
    set -e
    if [ "${rc}" -eq 1 ]; then
        exit 0
    fi
    if [ "${rc}" -ne 0 ]; then
        exit 1
    fi
    if [ "${iface}" = "eth0" ]; then
        error "Refusing eth0 (robot LAN). Pass the mirror USB-LAN interface with -i."
        exit 1
    fi
    if [ ! -f "${LOGGER}" ]; then
        error "Logger not found: ${LOGGER}"
        exit 1
    fi
    run_dir="${OUT_ROOT}/$(date +%Y%m%d_%H%M%S)_$$"
    mkdir -p "${run_dir}"
    chmod 700 "${run_dir}" 2>/dev/null || true
    log "Primary ${PRIMARY_IP} / secondary ${SECONDARY_IP} on ${iface}"
    log "Recording to ${run_dir}"
    "${PYTHON}" -u "${LOGGER}" -i "${iface}" --ip "${PRIMARY_IP}" "${SECONDARY_IP}" --out-dir "${run_dir}" &
    child=$!
    set +e
    wait "${child}"
    status=$?
    set -e
    child=0
    shopt -s nullglob
    new_pcaps=("${run_dir}"/*.pcap)
    shopt -u nullglob
    if [ "${#new_pcaps[@]}" -gt 0 ]; then
        upload_these "${new_pcaps[@]}" || status=1
    fi
    if [ "${stop_requested}" -eq 1 ]; then
        exit 0
    fi
    exit "${status}"
}

install_unit() {
    if ! touch "${UNIT_PATH}" 2>/dev/null; then
        error "Cannot write ${UNIT_PATH}"
        exit 1
    fi
    cat > "${UNIT_PATH}" <<EOF
[Unit]
Description=GNSS TCP capture
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${SCRIPT_DIR}
ExecStart=/bin/bash ${SCRIPT_DIR}/gnss_tcp_capture.sh run
KillMode=process
TimeoutStopSec=240
Restart=on-failure
RestartSec=5
StandardOutput=journal
StandardError=journal
SyslogIdentifier=gnss-tcp-capture

[Install]
WantedBy=multi-user.target
EOF
    "${SYSTEMCTL}" daemon-reload
    if ! "${SYSTEMCTL}" enable --now "${UNIT_NAME}"; then
        error "Failed to enable ${UNIT_NAME}"
        exit 1
    fi
    log "Installed and started ${UNIT_NAME}"
}

uninstall_unit() {
    "${SYSTEMCTL}" disable --now "${UNIT_NAME}" 2>/dev/null || true
    rm -f "${UNIT_PATH}"
    "${SYSTEMCTL}" daemon-reload
    log "Removed ${UNIT_NAME}"
}

main() {
    local iface=""
    case "${1:-}" in
        install) install_unit ;;
        uninstall) uninstall_unit ;;
        run)
            shift
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    -i|--iface)
                        if [ "$#" -lt 2 ]; then
                            error "-i requires an interface name"
                            exit 1
                        fi
                        iface=$2
                        shift 2
                        ;;
                    *)
                        error "Unknown argument: $1"
                        usage
                        exit 1
                        ;;
                esac
            done
            run_capture "${iface}"
            ;;
        *)
            usage
            exit 1
            ;;
    esac
}

main "$@"
