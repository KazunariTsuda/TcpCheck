#!/bin/bash
#
# 主機 192.168.39.15 と副機 192.168.39.18 のパケットを記録する。
#
#   sudo ./gnss_tcp_capture.sh install
#   sudo ./gnss_tcp_capture.sh uninstall
#
# install で systemd に登録する。電源投入のたびに、同じディレクトリの lan_logger.py が記録を始める。
# PCAP は ${SCRIPT_DIR}/log/ に残す。回収は WinSCP などローカル経路で行う。
#
set -euo pipefail

PRIMARY_IP="192.168.39.15"
SECONDARY_IP="192.168.39.18"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOGGER="${GNSS_LAN_LOGGER:-${SCRIPT_DIR}/lan_logger.py}"
PYTHON="${GNSS_LAN_PYTHON:-python3}"
SYSTEMCTL="${GNSS_LAN_SYSTEMCTL:-systemctl}"
UNIT_NAME="gaas-gnss-tcp-capture.service"
UNIT_PATH="${GNSS_TCP_UNIT_PATH:-/etc/systemd/system/${UNIT_NAME}}"
OUT_ROOT="${GNSS_LAN_OUT_ROOT:-${SCRIPT_DIR}/log}"
SYSFS_NET="${GNSS_LAN_SYSFS_NET:-/sys/class/net}"

child=0
stop_requested=0

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >&2
}

error() {
    log "ERROR: $1"
}

usage() {
    echo "Usage: $0 install|uninstall|run" >&2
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
    mkdir -p "${OUT_ROOT}"
    trap on_stop TERM INT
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
TimeoutStopSec=30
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
