#!/usr/bin/env bash
# GaaS GNSS: bind existing static Ethernet profile to built-in LAN and prepare USB mirror NIC.
set -Eeuo pipefail
export LC_ALL=C
MAIN_IF=eth0
MIRROR_IF=eth1
MIRROR_PROFILE=mirror-eth1
EXPECTED_IP=192.168.39.100/24
MODE=${1:---check}
BACKUP=''
fail(){ printf 'ERROR: %s\n' "$*" >&2; exit 1; }
trap 'rc=$?; printf "ERROR: line %s (exit %s)\n" "$LINENO" "$rc" >&2; if [[ -n "$BACKUP" ]]; then printf "Backup: %s\nReview and run sudo bash %s/rollback.sh locally if needed.\n" "$BACKUP" "$BACKUP" >&2; fi; exit "$rc"' ERR
[[ $# -le 1 && ( "$MODE" == --check || "$MODE" == --apply ) ]] || fail 'Usage: sudo bash gnss_ethernet_setup.sh [--check|--apply]'
[[ $EUID == 0 ]] || fail 'Run with sudo.'
for c in nmcli ip ethtool readlink awk grep; do command -v "$c" >/dev/null || fail "Missing command: $c"; done
nmcli -t -f RUNNING general | grep -qx running || fail 'NetworkManager is not running.'
for dev in "$MAIN_IF" "$MIRROR_IF"; do [[ -d /sys/class/net/$dev ]] || fail "Missing interface $dev"; done
main_path=$(readlink -f /sys/class/net/$MAIN_IF/device)
mirror_path=$(readlink -f /sys/class/net/$MIRROR_IF/device)
[[ -d "$main_path" && -d "$mirror_path" ]] || fail 'Cannot identify physical devices.'
[[ ! "$main_path" =~ /usb[0-9]+/ && "$mirror_path" =~ /usb[0-9]+/ ]] || fail 'Expected eth0 to be non-USB and eth1 to be USB. Verify physical interfaces.'
mac_of(){
  local m
  m=$(ethtool -P "$1" 2>/dev/null | awk '/Permanent address:/ {print tolower($3)}') || true
  if [[ ! "$m" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ || "$m" == 00:00:00:00:00:00 ]]; then
    # Some USB NIC drivers do not implement ETHTOOL_GPERMADDR.
    if [[ $(cat "/sys/class/net/$1/addr_assign_type") == 0 ]]; then
      m=$(cat "/sys/class/net/$1/address")
    fi
    if [[ ! "$m" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ || "$m" == 00:00:00:00:00:00 ]]; then
      printf 'Cannot obtain permanent MAC of %s; check ethtool -P manually.\n' "$1" >&2; return 1
    fi
  fi
  printf '%s\n' "$m"
}
MAIN_MAC=$(mac_of "$MAIN_IF")
MIRROR_MAC=$(mac_of "$MIRROR_IF")
[[ "$MAIN_MAC" != "$MIRROR_MAC" ]] || fail 'MAC addresses are identical.'
# Look up exact profile name, then use UUID for all changes.
profiles(){ nmcli -t -e no -f NAME,UUID connection show | awk -F: -v n="$1" '$1==n {print $2}'; }
mirror_uuid=$(profiles "$MIRROR_PROFILE")
valid_uuid(){ [[ "$1" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; }
[[ -z "$mirror_uuid" ]] || valid_uuid "$mirror_uuid" || fail "Duplicate or invalid profile: $MIRROR_PROFILE"
get(){ local v; v=$(nmcli -e no -g "$2" connection show uuid "$1") || return; [[ "$v" == -- ]] && v=''; printf '%s' "$v"; }
active_dev(){ nmcli -t -e no -f UUID,DEVICE connection show --active | awk -F: -v u="$1" '$1==u {print $2}'; }
active_uuid(){ nmcli -t -e no -f UUID,DEVICE connection show --active | awk -F: -v d="$1" '$2==d {print $1}'; }
# Identify the existing static profile by its UUID and IPv4, not its name.
all_uuids=$(nmcli -t -e no -f UUID connection show)
candidates=()
while IFS= read -r u; do
  valid_uuid "$u" || continue
  [[ $(get "$u" connection.type) == 802-3-ethernet ]] || continue
  if [[ $(get "$u" ipv4.method) == manual && $(get "$u" ipv4.addresses) == "$EXPECTED_IP" ]]; then
    candidates+=("$u")
    printf 'Candidate: %s (%s)\n' "$(get "$u" connection.id)" "$u"
  fi
done <<< "$all_uuids"
[[ ${#candidates[@]} == 1 ]] || fail "Expected exactly one Ethernet profile with manual IP $EXPECTED_IP; found ${#candidates[@]}."
main_uuid=${candidates[0]}
MAIN_PROFILE=$(get "$main_uuid" connection.id)
[[ "$main_uuid" != "$mirror_uuid" ]] || fail 'Main and mirror profile are identical.'
old_if=$(get "$main_uuid" connection.interface-name)
old_mac=$(get "$main_uuid" 802-3-ethernet.mac-address)
old_dev=$(active_dev "$main_uuid")
old_main_priority=$(get "$main_uuid" connection.autoconnect-priority)
[[ $(get "$main_uuid" connection.type) == 802-3-ethernet ]] || fail 'Main profile is not Ethernet.'
[[ $(get "$main_uuid" connection.autoconnect) == yes ]] || fail "Main profile autoconnect is disabled; review manually."
[[ $(get "$main_uuid" ipv4.method) == manual && $(get "$main_uuid" ipv4.addresses) == "$EXPECTED_IP" ]] || fail "Expected existing manual IP $EXPECTED_IP; no changes made."
[[ -z "$old_dev" || "$old_dev" == "$MAIN_IF" || "$old_dev" == "$MIRROR_IF" ]] || fail "Main profile is active on unexpected device: $old_dev"
[[ -z "$old_if" || "$old_if" == "$MAIN_IF" || "$old_if" == "$MIRROR_IF" ]] || fail 'Unexpected existing main interface binding.'
[[ -z "$old_mac" || "${old_mac,,}" == "$MAIN_MAC" || "${old_mac,,}" == "$MIRROR_MAC" ]] || fail 'Unexpected existing main MAC binding.'
main_active=$(active_uuid "$MAIN_IF")
mirror_active=$(active_uuid "$MIRROR_IF")
[[ -z "$main_active" || "$main_active" == "$main_uuid" ]] || fail 'eth0 is occupied by another profile.'
other_mirror=''
if [[ -n "$mirror_active" && "$mirror_active" != "$main_uuid" && "$mirror_active" != "$mirror_uuid" ]]; then
  # Replace only an ordinary DHCP/disabled Ethernet connection on the intended USB NIC.
  [[ $(get "$mirror_active" connection.type) == 802-3-ethernet && -z $(get "$mirror_active" connection.master) && -z $(get "$mirror_active" ipv4.addresses) && -z $(get "$mirror_active" ipv6.addresses) ]] || fail 'eth1 has a non-simple profile; review manually.'
  case $(get "$mirror_active" ipv4.method) in auto|disabled) ;; *) fail 'eth1 has a non-DHCP IPv4 profile; review manually.';; esac
  case $(get "$mirror_active" ipv6.method) in auto|disabled|link-local|ignore) ;; *) fail 'eth1 has a non-simple IPv6 profile; review manually.';; esac
  other_mirror=$mirror_active
  printf 'eth1 currently uses %s; apply will switch it to mirror-eth1 without deleting its old profile.\n' "$(get "$other_mirror" connection.id)"
fi
# Both target profiles will use maximum autoconnect priority. Do not compete with
# another equally prioritized Ethernet profile (conservative even if bound elsewhere).
while IFS= read -r u; do
  valid_uuid "$u" || continue
  [[ "$u" != "$main_uuid" && "$u" != "$mirror_uuid" ]] || continue
  [[ $(get "$u" connection.type) == 802-3-ethernet ]] || continue
  if [[ $(get "$u" connection.autoconnect) == yes && $(get "$u" connection.autoconnect-priority) == 999 ]]; then
    fail "Other Ethernet profile has maximum autoconnect priority: $(get "$u" connection.id). Review manually."
  fi
done <<< "$all_uuids"
old_mirror_dev=''
old_mirror_priority=''
if [[ -n "$mirror_uuid" ]]; then
  mm=$(get "$mirror_uuid" 802-3-ethernet.mac-address)
  old_mirror_dev=$(active_dev "$mirror_uuid")
  old_mirror_priority=$(get "$mirror_uuid" connection.autoconnect-priority)
  [[ $(get "$mirror_uuid" connection.type) == 802-3-ethernet && $(get "$mirror_uuid" connection.interface-name) == "$MIRROR_IF" && "${mm,,}" == "$MIRROR_MAC" && $(get "$mirror_uuid" ipv4.method) == disabled && $(get "$mirror_uuid" ipv6.method) == disabled && $(get "$mirror_uuid" connection.autoconnect) == yes ]] || fail 'Existing mirror-eth1 differs from intended configuration. Review manually; not overwritten.'
  [[ -z "$old_mirror_dev" || "$old_mirror_dev" == "$MIRROR_IF" ]] || fail 'Mirror profile active on unexpected device.'
fi
printf '\nDevice / permanent MAC / current profile\n%s  %s  %s\n%s  %s  %s\n' "$MAIN_IF" "$MAIN_MAC" "${main_active:-none}" "$MIRROR_IF" "$MIRROR_MAC" "${mirror_active:-none}"
printf 'Main profile: %s (%s), active on %s\n' "$MAIN_PROFILE" "$main_uuid" "${old_dev:-none}"
printf 'Current binding: interface=%s MAC=%s\n' "${old_if:-unset}" "${old_mac:-unset}"
nmcli -f ipv4.method,ipv4.addresses,ipv4.gateway,ipv4.dns,connection.autoconnect connection show uuid "$main_uuid"
ip -br addr
printf '\nPlan: bind %s to %s / %s; keep IPv4, gateway, DNS and Wi-Fi settings; configure %s with IPv4/IPv6 disabled; set both target autoconnect priorities to 999.\n' "$MAIN_PROFILE" "$MAIN_IF" "$MAIN_MAC" "$MIRROR_IF"
mirror_carrier=$(nmcli -e no -g WIRED-PROPERTIES.CARRIER device show "$MIRROR_IF")
main_carrier=$(nmcli -e no -g WIRED-PROPERTIES.CARRIER device show "$MAIN_IF")
printf 'Carrier: %s=%s, %s=%s\n' "$MAIN_IF" "$main_carrier" "$MIRROR_IF" "$mirror_carrier"
if [[ "$mirror_carrier" != on || "$main_carrier" != on ]]; then
  printf 'WARNING: Ethernet carrier not ready. Connect both LAN cables to the hub before --apply.\n' >&2
fi
if [[ "$MODE" == --check ]]; then
  ip -4 route get 192.168.39.15 || true
  ip -4 route get 192.168.39.18 || true
  printf 'CHECK ONLY: No settings changed. (Check carrier before applying.)\n'; exit 0; fi
verify(){
  local r host
  ip -br addr
  nmcli device status
  [[ $(active_dev "$main_uuid") == "$MAIN_IF" && $(active_dev "$mirror_uuid") == "$MIRROR_IF" ]] || return 1
  ip -4 -o addr show dev "$MAIN_IF" | awk '{print $4}' | grep -Fxq "$EXPECTED_IP" || return 1
  [[ -z $(ip -o addr show dev "$MIRROR_IF" | awk '$3=="inet" || $3=="inet6" {print}') ]] || return 1
  for host in 192.168.39.15 192.168.39.18; do
    r=$(ip -4 route get "$host") || return 1
    printf '%s\n' "$r"
    [[ " $r " == *" dev $MAIN_IF "* && " $r " == *" src ${EXPECTED_IP%/*} "* ]] || return 1
  done
}
if [[ "$old_main_priority" == 999 && "$old_mirror_priority" == 999 && "$old_if" == "$MAIN_IF" && "${old_mac,,}" == "$MAIN_MAC" && "$old_dev" == "$MAIN_IF" && -n "$mirror_uuid" && "$old_mirror_dev" == "$MIRROR_IF" ]]; then
  verify || fail 'Already configured, but live verification failed.'
  printf 'Already configured. No changes made.\n'; exit 0
fi
[[ "$mirror_carrier" == on && "$main_carrier" == on ]] || fail 'Both Ethernet links must be up before applying. No changes made.'
[[ -t 0 && -t 1 ]] || fail 'Interactive local console required.'
[[ -z ${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-} ]] || fail 'Do not apply over SSH. Use local console.'
printf '\nWARNING: Stop robot operation. Network may disconnect. Use a local console.\nType APPLY to proceed: '
read -r answer
[[ "$answer" == APPLY ]] || { printf 'Cancelled. No settings changed.\n'; exit 0; }
umask 077
BACKUP=$(mktemp -d "/root/gnss_ethernet_backup_$(date +%Y%m%d_%H%M%S)_XXXXXX")
[[ ! -d /etc/netplan ]] || cp -a /etc/netplan "$BACKUP/netplan"
[[ ! -d /etc/NetworkManager/system-connections ]] || cp -a /etc/NetworkManager/system-connections "$BACKUP/system-connections"
nmcli connection show uuid "$main_uuid" > "$BACKUP/main_profile.txt"
nmcli connection show --active > "$BACKUP/active_before.txt"
ip -br addr > "$BACKUP/addresses_before.txt"
ip route show table all > "$BACKUP/routes_before.txt"
created=no
if [[ -z "$mirror_uuid" ]]; then mirror_uuid=$(cat /proc/sys/kernel/random/uuid); created=yes; fi
# Generate recovery commands before touching network. Existing mirror profile is not deleted.
{
  printf '#!/usr/bin/env bash\nset -u\n# Run only on the local console, robot stopped.\n'
  printf 'nmcli connection down uuid %q || true\n' "$main_uuid"
  if [[ "$created" == yes ]]; then
    printf 'if nmcli connection show uuid %q >/dev/null 2>&1; then\n  nmcli connection delete uuid %q || exit 1\nfi\n' "$mirror_uuid" "$mirror_uuid"
  else
    if [[ -z "$old_mirror_dev" ]]; then printf 'nmcli connection down uuid %q || true\n' "$mirror_uuid"; fi
    printf 'nmcli connection modify uuid %q connection.autoconnect-priority %q || exit 1\n' "$mirror_uuid" "$old_mirror_priority"
  fi
  printf 'nmcli connection modify uuid %q connection.interface-name %q 802-3-ethernet.mac-address %q connection.autoconnect-priority %q || exit 1\n' "$main_uuid" "$old_if" "$old_mac" "$old_main_priority"
  if [[ -n "$old_dev" ]]; then printf 'nmcli -w 30 connection up uuid %q ifname %q || exit 1\n' "$main_uuid" "$old_dev"; fi
  if [[ -n "$old_mirror_dev" ]]; then printf 'nmcli -w 30 connection up uuid %q ifname %q || exit 1\n' "$mirror_uuid" "$old_mirror_dev"; fi
  if [[ -n "$other_mirror" ]]; then printf 'nmcli -w 30 connection up uuid %q ifname %q || exit 1\n' "$other_mirror" "$MIRROR_IF"; fi
  printf 'ip -br addr\nnmcli device status\n'
} > "$BACKUP/rollback.sh"
chmod 700 "$BACKUP/rollback.sh"
printf 'Backup and rollback: %s\n' "$BACKUP"
nmcli connection modify uuid "$main_uuid" connection.interface-name "$MAIN_IF" 802-3-ethernet.mac-address "$MAIN_MAC" connection.autoconnect-priority 999
# A profile may be deactivated by NetworkManager after changing its binding.
if [[ -n $(active_dev "$main_uuid") && $(active_dev "$main_uuid") != "$MAIN_IF" ]]; then nmcli -w 30 connection down uuid "$main_uuid"; fi
if [[ $(active_dev "$main_uuid") != "$MAIN_IF" ]]; then nmcli -w 30 connection up uuid "$main_uuid" ifname "$MAIN_IF"; fi
if [[ "$created" == yes ]]; then
  nmcli connection add type ethernet con-name "$MIRROR_PROFILE" ifname "$MIRROR_IF" connection.uuid "$mirror_uuid" 802-3-ethernet.mac-address "$MIRROR_MAC" ipv4.method disabled ipv6.method disabled connection.autoconnect yes connection.autoconnect-priority 999
else
  nmcli connection modify uuid "$mirror_uuid" connection.autoconnect-priority 999
fi
if [[ $(active_dev "$mirror_uuid") != "$MIRROR_IF" ]]; then nmcli -w 30 connection up uuid "$mirror_uuid" ifname "$MIRROR_IF"; fi
if ! verify; then printf 'Live verification failed. Review settings or use local rollback: sudo bash %s/rollback.sh\n' "$BACKUP" >&2; exit 1; fi
printf '\nSUCCESS: Ethernet assignments and routes verified.\nBackup: %s\n' "$BACKUP"
printf 'Next: verify GNSS TCP / mirrored ACK, then reboot and verify again.\n'
