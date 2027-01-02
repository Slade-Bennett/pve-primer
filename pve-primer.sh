#!/usr/bin/env bash
#
# pve-primer - post-install and ISO library TUI for a Proxmox VE 9 lab node
#
# One command (run as root on the node):
#   bash -c "$(curl -fsSL <raw URL of this file>)"
# The first run installs itself, so afterwards the command is just: pve-primer
#
# Run with --help for the non-interactive options.
#
# The Windows 11 catalogue lookup and ESD-to-ISO steps are adapted from quickemu's
# quickget (https://github.com/quickemu-project/quickemu), MIT License,
# Copyright (c) 2020 Wimpy's World.

set -uo pipefail
export LC_ALL=C

VERSION="1.11.0"
# The public GitHub repository this tool updates itself from, as owner/name. If you fork it, change
# this line. Add @branch to follow one branch instead of releases, tags and the default branch.
UPDATE_REPO="Slade-Bennett/pve-primer"
APP="pve-primer"
INSTALL_PATH="/usr/local/sbin/${APP}"
STATE_DIR="/var/lib/${APP}"
BACKUP_DIR="/var/backups/${APP}/$(date +%Y%m%d-%H%M%S)"
CONF_DIR="/root/.config/${APP}"
TOKEN_FILE="${CONF_DIR}/rhsm-token"
TOKEN_USED="${CONF_DIR}/rhsm-last-used"      # its timestamp is the last accepted sign-in
TOKEN_BAD="${CONF_DIR}/rhsm-rejected"        # present after Red Hat refuses the saved token
RENEW_UNIT="${APP}-token-renew"
PREVIOUS="${STATE_DIR}/previous-version.sh"
LOG="/var/log/${APP}.log"
NAG_HELPER="/usr/local/sbin/${APP}-nag"
NAG_HOOK="/etc/apt/apt.conf.d/99-${APP}-nag"
KEYRING="/usr/share/keyrings/proxmox-archive-keyring.gpg"
WIN_LANG="${WIN_LANG:-en-us}"

DRY_RUN=0
ASSUME_YES=0
ANY_CPU=0
STORAGE=""
ISO_DIR=""
WORK=""
MOUNTS=()
RESULTS=()
LAST_ERR=""
FAILED=0

# id|label|approximate size (GiB)
CATALOG=(
  "win11|Windows 11 Pro|7"
  "ws2025|Windows Server 2025 Evaluation|8"
  "ws2022|Windows Server 2022 Evaluation|5"
  "virtio|VirtIO Drivers for Windows|1"
  "rhel10|Red Hat Enterprise Linux 10|10"
  "rhel9|Red Hat Enterprise Linux 9|13"
  "rhel8|Red Hat Enterprise Linux 8|14"
  "rocky10|Rocky Linux 10|10"
  "rocky9|Rocky Linux 9|13"
  "ubuntu2604|Ubuntu Server 26.04 LTS|3"
  "ubuntu2404|Ubuntu Server 24.04 LTS|4"
  "debian|Debian Stable (Network Install)|1"
  "opnsense|OPNsense|3"
  "pfsense|pfSense CE (Offline Installer)|2"
)

# ---------------------------------------------------------------- output ----

log()  { [ "$DRY_RUN" = 1 ] || printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null; }
info() { printf '  \033[36m-\033[0m %s\n' "$*"; log "INFO  $*"; }
ok()   { local m="$*"; [ "$DRY_RUN" = 1 ] && m="(would be) $m"; printf "  \033[32m+\033[0m %s\n" "$m"; log "OK    $*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*" >&2; log "WARN  $*"; }
err()  { LAST_ERR="$*"; printf '  \033[31mx\033[0m %s\n' "$*" >&2; log "ERROR $*"; }
die()  { err "$*"; exit 1; }
head1() { printf '\n\033[1m== %s\033[0m\n' "$*"; log "== $*"; }
# result <Done|Current|Dry run|Failed> <name> ; failures also show the last error
result() {
  RESULTS+=("$(printf '%-9s %s' "$1" "$2")")
  if [ "$1" = Failed ]; then
    FAILED=1
    [ -z "$LAST_ERR" ] || RESULTS+=("$(printf '%-9s %s' '' "$LAST_ERR")")
  fi
}

# Runs a command that changes the system, or only prints it in a dry run
run() {
  if [ "$DRY_RUN" = 1 ]; then printf '    [dry run] %s\n' "$*"; return 0; fi
  log "RUN   $*"
  "$@"
}

# Writes stdin to a file, keeping a backup of what was there
write_file() {
  local path="$1" mode="${2:-644}" new
  new="$(cat; printf x)"; new="${new%x}"
  if [ -f "$path" ] && printf '%s' "$new" | cmp -s - "$path"; then return 0; fi
  if [ "$DRY_RUN" = 1 ]; then
    printf '    [dry run] write %s:\n' "$path"
    printf '%s' "$new" | sed 's/^/      | /'
    return 0
  fi
  backup "$path"
  mkdir -p "$(dirname "$path")" || return 1
  printf '%s' "$new" >"${path}.${APP}.tmp" || return 1
  chmod "$mode" "${path}.${APP}.tmp" && mv -f "${path}.${APP}.tmp" "$path"
}

backup() {
  [ -f "$1" ] && [ "$DRY_RUN" = 0 ] || return 0
  mkdir -p "${BACKUP_DIR}$(dirname "$1")" && cp -a "$1" "${BACKUP_DIR}$1"
}

cleanup() {
  local m
  for m in "${MOUNTS[@]}"; do umount "$m" 2>/dev/null; done
  # Refuse to delete a work folder that still has something mounted inside it
  if [ -n "$WORK" ] && [ -d "$WORK" ] && ! grep -q " ${WORK}/" /proc/mounts; then
    rm -rf --one-file-system "$WORK"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fetch() {
  curl --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --connect-timeout 20 --max-time 120 --retry 3 "$@"
}

need_pkgs() {
  local p missing=()
  for p in "$@"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'ok installed' || missing+=("$p")
  done
  [ ${#missing[@]} -eq 0 ] && return 0
  info "Installing helper packages: ${missing[*]}"
  if ! run env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"; then
    # A fresh node has no package lists until the repositories are fixed
    run apt-get update && run env DEBIAN_FRONTEND=noninteractive \
      apt-get install -y --no-install-recommends "${missing[@]}" || {
      err "Could not install ${missing[*]}. Run the repository step first."; return 1; }
  fi
}

# ------------------------------------------------------------- host tasks ----

in_cluster() { [ -f /etc/pve/corosync.conf ]; }

pve_no_sub_active() {
  local f
  for f in /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    awk 'BEGIN{RS="";IGNORECASE=0}
      /(^|\n)Components:[^\n]*pve-no-subscription/ && !/(^|\n)Enabled:[ \t]*(no|false|0)/ && !/(^|\n)#[ \t]*Types:/ {f=1}
      END{exit !f}' "$f" && return 0
  done
  grep -qsE '^[[:space:]]*deb .*pve-no-subscription' /etc/apt/sources.list /etc/apt/sources.list.d/*.list
}

ceph_no_sub_active() {
  local f
  for f in /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    awk 'BEGIN{RS=""}
      /download\.proxmox\.com\/debian\/ceph-/ && !/(^|\n)Enabled:[ \t]*(no|false|0)/ {f=1}
      END{exit !f}' "$f" && return 0
  done
  return 1
}

task_repos() {
  head1 "$(task_label repos)"
  local f ceph="" new
  ceph="$(grep -rhoE 'debian/ceph-[a-z]+' /etc/apt/sources.list.d/ 2>/dev/null | head -1 | sed 's|debian/||')"

  # deb822 files: switch off only the stanzas that point at the enterprise server
  for f in /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] && grep -q 'enterprise\.proxmox\.com' "$f" || continue
    new="$(awk 'BEGIN{RS="";FS="\n"}
      { if (NR>1) print ""
        ent = ($0 ~ /(^|\n)URIs:[^\n]*enterprise\.proxmox\.com/)
        for (i=1;i<=NF;i++) if (!(ent && $i ~ /^Enabled:/)) print $i
        if (ent) print "Enabled: no" }' "$f"; printf x)"
    printf '%s' "${new%x}" | write_file "$f" || return 1
    ok "Enterprise repository disabled in $(basename "$f")"
  done
  # Old one-line format
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
    [ -f "$f" ] && grep -qE '^[[:space:]]*deb .*enterprise\.proxmox\.com' "$f" || continue
    sed -E 's/^[[:space:]]*(deb .*enterprise\.proxmox\.com.*)/# \1/' "$f" | write_file "$f" || return 1
    ok "Enterprise repository disabled in $(basename "$f")"
  done

  if pve_no_sub_active; then
    ok "pve-no-subscription is already enabled"
  else
    f=/etc/apt/sources.list.d/proxmox.sources
    { if [ -s "$f" ]; then cat "$f"; echo; fi
      printf 'Types: deb\nURIs: http://download.proxmox.com/debian/pve\nSuites: trixie\nComponents: pve-no-subscription\nSigned-By: %s\n' "$KEYRING"
    } | write_file "$f" || return 1
    ok "pve-no-subscription enabled"
  fi

  if [ -n "$ceph" ] && ! ceph_no_sub_active; then
    f=/etc/apt/sources.list.d/ceph-no-subscription.sources
    printf 'Types: deb\nURIs: http://download.proxmox.com/debian/%s\nSuites: trixie\nComponents: no-subscription\nSigned-By: %s\n' \
      "$ceph" "$KEYRING" | write_file "$f" || return 1
    ok "Ceph no-subscription enabled (${ceph})"
  fi
  run apt-get update || { err "apt-get update failed"; return 1; }
  ok "Package lists refreshed"
}

task_update() {
  head1 "$(task_label update)"
  local pkg before
  pkg="$(microcode_pkg)"; before="$(pkg_version "$pkg")"
  run apt-get update || { err "apt-get update failed"; return 1; }
  run env DEBIAN_FRONTEND=noninteractive apt-get -y \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade \
    || { err "The upgrade failed; see the output above"; return 1; }
  if [ -n "$before" ] && [ "$(pkg_version "$pkg")" != "$before" ]; then microcode_pending; fi
  ok "System is up to date"
}

# --- CPU microcode: loaded by the kernel at each boot, from a package that covers one vendor ---

microcode_pkg() {
  case "$(awk -F': *' '/^vendor_id/{print $2; exit}' /proc/cpuinfo)" in
    GenuineIntel) echo intel-microcode ;;
    AuthenticAMD) echo amd64-microcode ;;
  esac
}
pkg_version() { # empty when the package is not installed
  [ -n "$1" ] && dpkg-query -W -f='${Status}|${Version}' "$1" 2>/dev/null | sed -n 's/^.* ok installed|//p'
}
microcode_running() { awk -F': *' '/^microcode/{print $2; exit}' /proc/cpuinfo; }
in_vm() { grep -qm1 '^flags.* hypervisor' /proc/cpuinfo; }
microcode_pending() { run touch /run/${APP}.reboot /run/${APP}.microcode; }

# Succeeds when every active Debian source includes the firmware section, so that
# later microcode updates arrive with ordinary package updates
firmware_repo_on() {
  local f seen=1
  for f in /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    awk 'BEGIN{RS="";FS="\n"}
      /(^|\n)URIs:[^\n]*debian\.org/ && !/(^|\n)Enabled:[ \t]*(no|false|0)/ && /(^|\n)Types:[^\n]*deb([ \t\n]|$)/ {
        seen=1; if ($0 !~ /(^|\n)Components:[^\n]*[ \t]non-free-firmware([ \t\n]|$)/) bad=1 }
      END{exit bad ? 2 : !seen}' "$f"
    case $? in 0) seen=0 ;; 2) return 1 ;; esac
  done
  while IFS= read -r f; do
    seen=0; [[ " $f " == *" non-free-firmware "* ]] || return 1
  done < <(grep -hsE '^[[:space:]]*deb .*debian\.org' /etc/apt/sources.list /etc/apt/sources.list.d/*.list)
  return "$seen"
}

firmware_repo_enable() {
  local f new
  for f in /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] && grep -qE '^URIs:.*debian\.org' "$f" || continue
    new="$(awk 'BEGIN{RS="";FS="\n"}
      { if (NR>1) print ""
        deb = ($0 ~ /(^|\n)URIs:[^\n]*debian\.org/ && $0 !~ /(^|\n)Enabled:[ \t]*(no|false|0)/)
        for (i=1;i<=NF;i++) {
          if (deb && $i ~ /^Components:/ && $i !~ /[ \t]non-free-firmware([ \t]|$)/) { sub(/[ \t]+$/, "", $i); $i = $i " non-free-firmware" }
          print $i } }' "$f"; printf x)"
    printf '%s' "${new%x}" | write_file "$f" || return 1
  done
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
    [ -f "$f" ] && grep -qE '^[[:space:]]*deb .*debian\.org' "$f" || continue
    sed -E '/^[[:space:]]*deb .*debian\.org/{/[[:space:]]non-free-firmware([[:space:]]|$)/!s/[[:space:]]*$/ non-free-firmware/}' "$f" \
      | write_file "$f" || return 1
  done
}

task_microcode() {
  head1 "$(task_label microcode)"
  local pkg before
  pkg="$(microcode_pkg)"
  [ -n "$pkg" ] || { err "No microcode package exists for this CPU"; return 1; }
  if in_vm; then err "This node is itself a virtual machine, so microcode belongs on its host"; return 1; fi
  info "CPU: $(awk -F': *' '/^model name/{print $2; exit}' /proc/cpuinfo), running microcode $(microcode_running)"
  if ! firmware_repo_on; then
    firmware_repo_enable || return 1
    [ "$DRY_RUN" = 1 ] || firmware_repo_on || { err "No active Debian repository was found to add non-free-firmware to"; return 1; }
    ok "Debian non-free-firmware section enabled. It stays on so new microcode arrives with updates"
  fi
  run apt-get update || { err "apt-get update failed"; return 1; }
  before="$(pkg_version "$pkg")"
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg" || { err "Could not install $pkg"; return 1; }
  if [ "$DRY_RUN" = 0 ] && [ "$(pkg_version "$pkg")" != "$before" ]; then
    [ -n "$before" ] || microcode_running >"${STATE_DIR}/microcode-before"
    microcode_pending
  fi
  ok "$pkg $(pkg_version "$pkg") installed. A newer microcode, if there is one, loads at the next boot"
}

microcode_blocked() {
  local pkg was now
  pkg="$(microcode_pkg)"; now="$(microcode_running)"
  if [ -z "$pkg" ]; then echo "Not Available for This CPU"; return; fi
  if in_vm; then echo "Not Used in a VM"; return; fi
  [ -n "$(pkg_version "$pkg")" ] && firmware_repo_on || return 0
  if [ -f /run/${APP}.microcode ]; then echo "Done, Reboot Needed"; return; fi
  was="$(cat "${STATE_DIR}/microcode-before" 2>/dev/null)"
  if [ -n "$was" ] && [ "$was" != "$now" ]; then echo "Done, ${was} to ${now}"; else echo "Already Done (${now})"; fi
}

reboot_needed() {
  local newest
  newest="$(find /boot -maxdepth 1 -name 'vmlinuz-*-pve' -printf '%f\n' 2>/dev/null | sed 's/^vmlinuz-//' | sort -V | tail -1)"
  [ -f /run/${APP}.reboot ] || { [ -n "$newest" ] && [ "$newest" != "$(uname -r)" ]; }
}

# The popup lives in checked_command(). The helper makes that function run the requested
# action straight away. It is reapplied by an apt hook, because updates replace the file.
nag_helper_body() {
  cat <<'EOF'
#!/bin/sh
# Installed by pve-primer. Skips the subscription popup in the Proxmox web UI.
dir=/usr/share/javascript/proxmox-widget-toolkit
rc=1
for f in "$dir/proxmoxlib.js" "$dir/proxmoxlib.min.js"; do
  [ -s "$f" ] || continue
  if ! grep -q 'pve-primer-nag' "$f"; then
    perl -0pi -e 's/(checked_command\s*:\s*function\s*\(\s*(\w+)\s*\)\s*\{)/$1 $2(); return "pve-primer-nag"; /' "$f"
  fi
  if grep -q 'pve-primer-nag' "$f"; then
    [ "$rc" = 2 ] || rc=0
  else
    echo "pve-primer: $f has changed and the subscription popup patch no longer fits" >&2
    rc=2
  fi
done
# As an apt hook this must never make a package operation fail
[ "$1" = "--hook" ] && exit 0
exit "$rc"
EOF
}

install_nag_files() {
  nag_helper_body | write_file "$NAG_HELPER" 755 || return 1
  printf 'DPkg::Post-Invoke { "[ ! -x %s ] || %s --hook"; };\n' "$NAG_HELPER" "$NAG_HELPER" | write_file "$NAG_HOOK" || return 1
}

task_nag() {
  head1 "$(task_label nag)"
  install_nag_files || return 1
  if ! run "$NAG_HELPER"; then
    err "The notice could not be patched on this version of the web UI"; return 1
  fi
  ok "Notice removed. Hard-refresh the browser (Ctrl+Shift+R) to see it"
}

task_nag_restore() {
  head1 "$(task_label nag_restore)"
  run rm -f "$NAG_HOOK" "$NAG_HELPER"
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall proxmox-widget-toolkit || return 1
  ok "Original web UI files restored"
}

task_ha_off() {
  head1 "$(task_label ha_off)"
  if in_cluster; then
    err "This node is in a cluster, so the HA services were left alone"; return 1
  fi
  run systemctl disable --now pve-ha-lrm.service pve-ha-crm.service || return 1
  ok "HA services stopped and disabled"
}

task_ha_on() {
  head1 "$(task_label ha_on)"
  run systemctl enable --now pve-ha-crm.service pve-ha-lrm.service || return 1
  ok "HA services enabled"
}

iommu_params() {
  if grep -qm1 GenuineIntel /proc/cpuinfo; then echo "intel_iommu=on iommu=pt"; else echo "iommu=pt"; fi
}

# edit_words <add|del> <current words> <params> : prints the new word list
edit_words() {
  local mode="$1" words=" $2 " p
  for p in $3; do
    words="${words// $p / }"
    [ "$mode" = add ] && words="${words}${p} "
  done
  echo "$words" | xargs
}

iommu_edit() {
  local mode="$1" params cur new changed=0
  params="$(iommu_params)"
  # GRUB, used on most installs
  if [ -f /etc/default/grub ]; then
    cur="$(sed -nE 's/^GRUB_CMDLINE_LINUX_DEFAULT="(.*)"[[:space:]]*$/\1/p' /etc/default/grub | tail -1)"
    if ! grep -qE '^GRUB_CMDLINE_LINUX_DEFAULT="[^"]*"[[:space:]]*$' /etc/default/grub; then
      err "GRUB_CMDLINE_LINUX_DEFAULT is missing or in an unexpected format in /etc/default/grub"; return 1
    fi
    new="$(edit_words "$mode" "$cur" "$params")"
    if [ "$new" != "$cur" ]; then
      NEW="$new" awk '/^GRUB_CMDLINE_LINUX_DEFAULT=/{print "GRUB_CMDLINE_LINUX_DEFAULT=\"" ENVIRON["NEW"] "\""; next} {print}' \
        /etc/default/grub | write_file /etc/default/grub || return 1
      changed=1
    fi
    run update-grub || return 1
  fi
  # systemd-boot, used on UEFI installs with ZFS
  if [ -f /etc/kernel/cmdline ]; then
    cur="$(head -1 /etc/kernel/cmdline)"
    new="$(edit_words "$mode" "$cur" "$params")"
    if [ "$new" != "$cur" ]; then
      printf '%s\n' "$new" | write_file /etc/kernel/cmdline || return 1
      changed=1
    fi
    run proxmox-boot-tool refresh || return 1
  fi
  [ "$changed" = 1 ] && run touch /run/${APP}.reboot
  return 0
}

task_iommu_on() {
  head1 "$(task_label iommu_on)"
  iommu_edit add || return 1
  printf 'vfio\nvfio_iommu_type1\nvfio_pci\n' | write_file /etc/modules-load.d/${APP}-vfio.conf || return 1
  ok "Kernel options set: $(iommu_params). Takes effect after a reboot"
  info "VT-d or AMD-Vi must also be on in the BIOS. No device was bound to VFIO"
}

task_iommu_off() {
  head1 "$(task_label iommu_off)"
  iommu_edit del || return 1
  run rm -f /etc/modules-load.d/${APP}-vfio.conf
  ok "Kernel options removed. Takes effect after a reboot"
}

task_label() {
  case "$1" in
    repos) echo "Switch to No-Subscription Repositories" ;;
    update) echo "Update All Packages" ;;
    microcode) echo "Install CPU Microcode Updates" ;;
    nag) echo "Remove Subscription Notice" ;;
    nag_restore) echo "Restore Subscription Notice" ;;
    ha_off) echo "Disable High Availability Services" ;;
    ha_on) echo "Enable High Availability Services" ;;
    iommu_on) echo "Enable IOMMU (PCI/GPU Passthrough)" ;;
    iommu_off) echo "Disable IOMMU (PCI/GPU Passthrough)" ;;
  esac
}

# --- Current state, used by the menus so finished settings are shown but not offered ---

enterprise_active() {
  local f
  for f in /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    awk 'BEGIN{RS=""}
      /(^|\n)URIs:[^\n]*enterprise\.proxmox\.com/ && !/(^|\n)Enabled:[ \t]*(no|false|0)/ {f=1}
      END{exit !f}' "$f" && return 0
  done
  grep -qsE '^[[:space:]]*deb .*enterprise\.proxmox\.com' /etc/apt/sources.list /etc/apt/sources.list.d/*.list
}

repos_done() {
  enterprise_active && return 1
  pve_no_sub_active || return 1
  ! grep -rqsE 'debian/ceph-[a-z]+' /etc/apt/sources.list.d/ || ceph_no_sub_active
}

# Checks the files themselves, so the option comes back if an update ever undoes the change
nag_done() {
  local f found=1
  [ -x "$NAG_HELPER" ] && [ -f "$NAG_HOOK" ] || return 1
  for f in /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.min.js; do
    [ -s "$f" ] || continue
    grep -q 'pve-primer-nag' "$f" || return 1
    found=0
  done
  return "$found"
}

has_words() { # <line> <words> <all|any>
  local w hit=0 miss=0
  for w in $2; do if [[ " $1 " == *" $w "* ]]; then hit=1; else miss=1; fi; done
  if [ "$3" = all ]; then [ "$miss" = 0 ]; else [ "$hit" = 1 ]; fi
}

iommu_configured() { # <all|any>: are the kernel options in every (or any) boot config file
  local params seen=0 line
  params="$(iommu_params)"
  if [ -f /etc/default/grub ]; then
    line="$(sed -nE 's/^GRUB_CMDLINE_LINUX_DEFAULT="(.*)"[[:space:]]*$/\1/p' /etc/default/grub | tail -1)"
    if has_words "$line" "$params" "$1"; then seen=1; elif [ "$1" = all ]; then return 1; fi
  fi
  if [ -f /etc/kernel/cmdline ]; then
    if has_words "$(head -1 /etc/kernel/cmdline)" "$params" "$1"; then seen=1; elif [ "$1" = all ]; then return 1; fi
  fi
  [ "$seen" = 1 ]
}

vfio_loaded_at_boot() { grep -qsE '^[[:space:]]*vfio' /etc/modules /etc/modules-load.d/*.conf; }

ha_any_enabled() {
  timeout -k 2 5 systemctl is-enabled --quiet pve-ha-lrm.service 2>/dev/null \
    || timeout -k 2 5 systemctl is-enabled --quiet pve-ha-crm.service 2>/dev/null
}
ha_all_enabled() {
  timeout -k 2 5 systemctl is-enabled --quiet pve-ha-lrm.service 2>/dev/null \
    && timeout -k 2 5 systemctl is-enabled --quiet pve-ha-crm.service 2>/dev/null
}

# Prints why a task cannot be chosen right now, or nothing when it can
task_blocked() {
  case "$1" in
    repos) repos_done && echo "Already Done" ;;
    microcode) microcode_blocked ;;
    nag) nag_done && echo "Already Done" ;;
    ha_off) if in_cluster; then echo "Node Is in a Cluster"; elif ! ha_any_enabled; then echo "Already Done"; fi ;;
    iommu_on)
      if iommu_configured all && vfio_loaded_at_boot; then
        if has_words "$(cat /proc/cmdline)" "$(iommu_params)" all; then echo "Already Done"; else echo "Done, Reboot Needed"; fi
      fi ;;
    ha_on) ha_all_enabled && echo "Already On" ;;
    iommu_off) iommu_configured any || [ -f /etc/modules-load.d/${APP}-vfio.conf ] || echo "Not Enabled" ;;
    nag_restore) [ -f "$NAG_HOOK" ] || [ -f "$NAG_HELPER" ] || echo "Not Removed" ;;
  esac
  return 0
}

# split_tasks <task>... ; sets OPEN_TASKS, and BLOCKED_TEXT with one line per unavailable task.
# whiptail cannot grey out a row, so these are listed above the choices instead.
split_tasks() {
  local t why
  OPEN_TASKS=(); BLOCKED_TEXT=""; BLOCKED_LINES=0
  for t in "$@"; do
    why="$(task_blocked "$t")"
    if [ -n "$why" ]; then
      BLOCKED_TEXT+="$(printf '%-40s %s' "$(task_label "$t")" "$why")"$'\n'
      BLOCKED_LINES=$((BLOCKED_LINES + 1))
    else OPEN_TASKS+=("$t"); fi
  done
}

run_task() {
  LAST_ERR=""
  if "task_$1"; then result "Done" "$(task_label "$1")"; else result "Failed" "$(task_label "$1")"; fi
}

# ---------------------------------------------------------------- storage ----

# Unreachable network storage can make these wait forever, so they are given a limit
list_storages() { timeout -k 2 20 pvesm status --content iso 2>/dev/null | awk 'NR>1 && $3=="active"{print $1, $2, $6}'; }

storage_dir() {
  local p
  p="$(timeout -k 2 20 pvesm path "$1:iso/probe.iso" 2>/dev/null)" || return 1
  [[ "$p" == /*/probe.iso ]] && dirname "$p"
}

use_storage() {
  ISO_DIR="$(storage_dir "$1")" || { err "Storage '$1' cannot hold ISO images"; return 1; }
  STORAGE="$1"
  [ "$DRY_RUN" = 1 ] || { mkdir -p "$ISO_DIR" "${STATE_DIR}/${STORAGE}"; } || return 1
}

pick_storage() {
  [ -n "$STORAGE" ] && [ -n "$ISO_DIR" ] && return 0
  [ -n "$STORAGE" ] && { use_storage "$STORAGE"; return; }
  local saved="" all
  all="$(list_storages)"
  [ -f "${STATE_DIR}/storage" ] && saved="$(cat "${STATE_DIR}/storage")"
  if [ -n "$saved" ] && awk '{print $1}' <<<"$all" | grep -qx -- "$saved"; then
    use_storage "$saved"; return
  fi
  local first count
  first="$(awk 'NR==1{print $1}' <<<"$all")"
  count="$(grep -c . <<<"$all")"
  [ -n "$first" ] || { err "No active storage accepts ISO images, or Proxmox did not answer. Check with: pvesm status"; return 1; }
  if [ "$count" -gt 1 ] && [ "$TUI" = 1 ]; then choose_storage; else use_storage "$first"; fi
}

free_kib() { timeout -k 2 10 df -Pk "$1" 2>/dev/null | awk 'NR==2{v=$4} END{print v+0}'; }

need_space() { # <dir> <bytes>
  local free want
  free="$(free_kib "$1")"; want=$(($2 / 1024 + 1048576))   # keep 1 GiB spare
  [ -n "$free" ] && [ "$free" -ge "$want" ] && return 0
  err "Not enough space in $1: needs $((want / 1048576 + 1)) GiB, has $((${free:-0} / 1048576)) GiB"
  return 1
}

# State files record what this tool downloaded. Only files listed there are ever removed.
state_get() { sed -n "s/^$2=//p" "${STATE_DIR}/${STORAGE}/$1" 2>/dev/null | head -1; }
state_set() { # id file key
  printf 'file=%s\nkey=%s\ndate=%s\n' "$2" "$3" "$(date '+%F %T')" >"${STATE_DIR}/${STORAGE}/$1"
}
# An image counts only while its file is really there, since it can also be deleted in the web UI
tracked() {
  local f
  f="$(state_get "$1" file)"
  [ -n "$f" ] && [ -f "${ISO_DIR}/$f" ]
}

# Drops records of images that were deleted by hand, so a file of the same name added later is
# not mistaken for this tool's. Skipped when no ISO is visible, as the storage may be unmounted.
forget_deleted() {
  local rec
  [ "$DRY_RUN" = 0 ] && compgen -G "${ISO_DIR}/*.iso" >/dev/null || return 0
  for rec in "${STATE_DIR}/${STORAGE}"/*; do
    [ -f "$rec" ] || continue
    tracked "$(basename "$rec")" || { log "INFO  $(state_get "$(basename "$rec")" file) was deleted outside this tool"; rm -f "$rec"; }
  done
}

iso_in_use() {
  grep -rlsF -- "${STORAGE}:iso/$1" /etc/pve/nodes/*/qemu-server /etc/pve/nodes/*/lxc 2>/dev/null \
    | sed -E 's|.*/([0-9]+)\.conf$|\1|' | sort -un | paste -sd, -
}

STALE_FILE() { echo "${STATE_DIR}/${STORAGE}/.stale"; }

remove_old() { # <file name>
  local used
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*\.iso$ ]] || return 0
  [ -f "${ISO_DIR}/$1" ] || return 0
  used="$(iso_in_use "$1")"
  if [ -n "$used" ]; then
    warn "Kept old image $1: still attached to guest ${used}. The next refresh will try again"
    grep -qxsF -- "$1" "$(STALE_FILE)" || echo "$1" >>"$(STALE_FILE)"
    return 0
  fi
  rm -f -- "${ISO_DIR}/$1" && ok "Removed old image $1"
}

sweep_stale() {
  local f list
  [ -s "$(STALE_FILE)" ] || return 0
  list="$(cat "$(STALE_FILE)")"; rm -f "$(STALE_FILE)"
  while IFS= read -r f; do
    # Skip anything that has become a current image again
    grep -qsxF -- "file=$f" "${STATE_DIR}/${STORAGE}"/* || remove_old "$f"
  done <<<"$list"
}

# -------------------------------------------------------------- downloads ----

looks_like_iso() { # ISO 9660 or UDF signature, so an error page is never kept as an image
  local sig
  sig="$(dd if="$1" bs=1 skip=32769 count=5 2>/dev/null | tr -d '\0')"
  [[ "$sig" == CD001 || "$sig" == BEA01 ]]
}

verify_sum() { # <file> <algo:hash>
  local algo="${2%%:*}" want="${2#*:}" have
  have="$("${algo}sum" "$1" | cut -d' ' -f1)"
  [ "${have,,}" = "${want,,}" ]
}

# download <url> <final path> <algo:hash or empty> <size or empty> <key> [allow http]
download() {
  local url="$1" dest="$2" sum="$3" size="$4" key="$5" proto='=https' part meta try have
  [ "${6:-}" = http ] && proto='=http,https'
  part="$(dirname "$dest")/.$(basename "$dest").part"; meta="${part}.key"
  if [ -f "$part" ] && [ "$(cat "$meta" 2>/dev/null)" != "$key" ]; then rm -f "$part"; fi
  printf '%s' "$key" >"$meta" || return 1
  have=0; [ -f "$part" ] && have="$(stat -c %s "$part")"
  if [ -n "$size" ]; then need_space "$(dirname "$dest")" $((size > have ? size - have : 0)) || return 1; fi

  for try in 1 2 3 4 5 6; do
    have=0; [ -f "$part" ] && have="$(stat -c %s "$part")"
    [ -n "$size" ] && [ "$have" -eq "$size" ] && break
    if [ -n "$size" ] && [ "$have" -gt "$size" ]; then rm -f "$part"; have=0; fi
    [ "$have" -gt 0 ] && info "Resuming at $((have / 1048576)) MiB"
    curl --disable --fail --location --proto "$proto" --proto-redir "$proto" --connect-timeout 20 \
      --speed-limit 1024 --speed-time 60 --continue-at - --progress-bar --output "$part" -- "$url" && break
    # Without a known size, a finished file makes the resume request fail; the checksum settles it
    if [ -z "$size" ] && [ -n "$sum" ] && [ -s "$part" ] && verify_sum "$part" "$sum"; then break; fi
    [ "$try" = 6 ] && { err "Download failed. Run it again to resume"; return 1; }
    warn "Transfer interrupted, retrying"; sleep $((try * 2))
  done

  if [ -n "$sum" ]; then
    info "Verifying checksum"
    verify_sum "$part" "$sum" || { rm -f "$part" "$meta"; err "Checksum mismatch, file discarded"; return 1; }
  elif [ -n "$size" ] && [ "$(stat -c %s "$part")" -ne "$size" ]; then
    rm -f "$part" "$meta"; err "Size does not match the server's, file discarded"; return 1
  fi
  mv -f "$part" "$dest" && rm -f "$meta"
}

# --------------------------------------------------------------- resolvers ----
# Each sets R_URL, R_NAME, R_KEY and, when the publisher provides them, R_SUM and R_SIZE.

reset_r() { R_URL=""; R_NAME=""; R_KEY=""; R_SUM=""; R_SIZE=""; R_KIND="iso"; }

head_url() { # follows redirects and sets H_URL, H_SIZE, H_DATE
  local out
  out="$(curl --disable --fail --silent --location --head --proto '=https' --proto-redir '=https' \
    --connect-timeout 20 --max-time 60 --retry 2 --write-out '\nEFFECTIVE %{url_effective}\n' -- "$1" | tr -d '\r')" || return 1
  H_URL="$(sed -n 's/^EFFECTIVE //p' <<<"$out")"
  H_SIZE="$(awk 'tolower($1)=="content-length:"{v=$2} END{print v}' <<<"$out")"
  H_DATE="$(sed -nE 's/^[Ll]ast-[Mm]odified: //p' <<<"$out" | tail -1)"
  [[ "$H_SIZE" =~ ^[0-9]+$ ]] || H_SIZE=""
}

resolve_virtio() {
  head_url "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso" || return 1
  R_URL="$H_URL"; R_SIZE="$H_SIZE"
  if [[ "$H_URL" =~ (virtio-win-[0-9][0-9.]*[0-9])(-[0-9]+)?(/|\.iso) ]]; then
    R_NAME="${BASH_REMATCH[1]}.iso"
  else
    R_NAME="virtio-win.iso"
  fi
  R_KEY="${H_URL}|${H_SIZE}|${H_DATE}"
}

# <base url> <sums file> <name regex>; handles both "hash  name" and "SHA256 (name) = hash"
resolve_sums() {
  local line
  line="$(fetch -- "$1/$2" | sed -nE \
    -e "s/^([0-9a-f]{64}) [ *]($3)\$/\2 \1/p" \
    -e "s/^SHA256 \(($3)\) = ([0-9a-f]{64})\$/\1 \2/p" | sort -V | tail -1)"
  [ -n "$line" ] || return 1
  R_NAME="${line%% *}"; R_SUM="sha256:${line##* }"
  R_URL="$1/$R_NAME"; R_KEY="$R_SUM"
  head_url "$R_URL" && R_SIZE="$H_SIZE"
  return 0
}

resolve_ubuntu2604() { resolve_sums https://releases.ubuntu.com/26.04 SHA256SUMS 'ubuntu-26\.04[0-9.]*-live-server-amd64\.iso'; }
resolve_ubuntu2404() { resolve_sums https://releases.ubuntu.com/24.04 SHA256SUMS 'ubuntu-24\.04[0-9.]*-live-server-amd64\.iso'; }
resolve_debian()  { resolve_sums https://cdimage.debian.org/debian-cd/current/amd64/iso-cd SHA256SUMS 'debian-[0-9.]+-amd64-netinst\.iso'; }
resolve_rocky9()  { resolve_sums https://download.rockylinux.org/pub/rocky/9/isos/x86_64 CHECKSUM 'Rocky-9\.[0-9]+-x86_64-dvd1?\.iso'; }
resolve_rocky10() { resolve_sums https://download.rockylinux.org/pub/rocky/10/isos/x86_64 CHECKSUM 'Rocky-10\.[0-9]+-x86_64-dvd1?\.iso'; }

# The checksum file has the version in its name, so the folder is read first
resolve_opnsense() {
  local base=https://pkg.opnsense.org/releases/mirror sums
  sums="$(fetch -- "$base/" | grep -oE 'OPNsense-[0-9.]+-checksums-amd64\.sha256' | sort -uV | tail -1)"
  [ -n "$sums" ] || return 1
  resolve_sums "$base" "$sums" 'OPNsense-[0-9.]+-dvd-amd64\.iso\.bz2' || return 1
  R_NAME="${R_NAME%.bz2}"; R_KIND=bz2
}

resolve_pfsense() {
  local base=https://atxfiles.netgate.com/mirror/downloads list gz sum
  # This server has been offline for weeks at a time, so curl's own error and its long retries don't help
  if ! list="$(fetch --retry 1 -- "$base/" 2>/dev/null)"; then
    err "Netgate's download server is not answering. Try again later, or use the Netgate Installer from pfsense.org/download"
    return 1
  fi
  gz="$(grep -oE 'pfSense-CE-[0-9.]+-RELEASE-amd64\.iso\.gz' <<<"$list" | sort -uV | tail -1)"
  if [ -z "$gz" ]; then
    err "Netgate's server has no pfSense CE ISO. Use the Netgate Installer from pfsense.org/download"
    return 1
  fi
  sum="$(fetch -- "$base/$gz.sha256" | grep -oE '[0-9a-f]{64}' | head -1)"
  if [ -z "$sum" ]; then err "Could not read Netgate's checksum for $gz"; return 1; fi
  R_URL="$base/$gz"; R_NAME="${gz%.gz}"; R_SUM="sha256:$sum"; R_KEY="$R_SUM"; R_KIND=gz
  head_url "$R_URL" && R_SIZE="$H_SIZE"
  return 0
}

# --- Red Hat: API documented in the RHEL installation guide ---

rhsm_token() {
  if [ -n "${RHSM_OFFLINE_TOKEN:-}" ]; then printf '%s' "$RHSM_OFFLINE_TOKEN"
  elif [ -s "$TOKEN_FILE" ]; then tr -d '[:space:]' <"$TOKEN_FILE"; else return 1; fi
}

RH_ACCESS=""; RH_ACCESS_AT=0
RH_CODE=""; RH_BODY=""; RH_LOC=""; RH_WHY=""

# rh_request <curl config on stdin> <url> [curl options]; sets RH_CODE, RH_BODY and RH_LOC.
# Secrets arrive on stdin, so they never appear in the process list.
rh_request() {
  local url="$1" tmp meta; shift
  tmp="$(mktemp)" || return 1
  meta="$(curl --disable --silent --proto '=https' --connect-timeout 10 --max-time 25 --retry 1 \
    --output "$tmp" --write-out '%{http_code} %{redirect_url}' "$@" -- "$url")"
  RH_CODE="${meta%% *}"; RH_LOC="${meta#* }"; RH_BODY="$(tr -d '\0' <"$tmp")"
  rm -f "$tmp"
  RH_WHY="$(jq -r '[.error.message?, .error_description?, .message?, (.error? | strings)] | map(select(. != null and . != "")) | .[0] // empty' \
    <<<"$RH_BODY" 2>/dev/null | tr -d '[:cntrl:]' | cut -c1-200)"
  [ "$RH_CODE" = 000 ] && RH_WHY="no connection to $(cut -d/ -f3 <<<"$url")"
  [[ "$RH_CODE" =~ ^[23] ]]
}

rh_reason() { echo "HTTP ${RH_CODE}${RH_WHY:+: $RH_WHY}"; }

rhsm_login() {
  # Access tokens are short-lived
  [ -n "$RH_ACCESS" ] && [ $((SECONDS - RH_ACCESS_AT)) -lt 600 ] && return 0
  local token
  need_pkgs jq || return 1
  RH_ACCESS=""
  token="$(rhsm_token)" || { err "No Red Hat token is saved. Choose 'Red Hat Token' in the menu"; return 1; }
  rh_request https://sso.redhat.com/auth/realms/redhat-external/protocol/openid-connect/token --data @- \
    < <(printf 'grant_type=refresh_token&client_id=rhsm-api&refresh_token=%s' "$token") \
    && RH_ACCESS="$(jq -r '.access_token // empty' <<<"$RH_BODY" 2>/dev/null)"
  if [ -z "$RH_ACCESS" ]; then
    if [[ "$RH_CODE" == 40[01] ]]; then
      [ -n "${RHSM_OFFLINE_TOKEN:-}" ] || [ "$DRY_RUN" = 1 ] || touch "$TOKEN_BAD"
      err "Red Hat rejected the token ($(rh_reason)). It is mistyped, cut short, expired or revoked"
    else err "Could not sign in to Red Hat ($(rh_reason)). This is not proof that the token is wrong"; fi
    return 1
  fi
  RH_ACCESS_AT=$SECONDS
  # Every accepted sign-in restarts the 30 days, unless it was a token from the environment
  [ -n "${RHSM_OFFLINE_TOKEN:-}" ] || token_used
  return 0
}

# --- Token expiry: Red Hat keeps an offline token alive while it is used at least every 30 days ---

token_used() { [ "$DRY_RUN" = 1 ] || { touch "$TOKEN_USED" && rm -f "$TOKEN_BAD"; }; }

token_last_used() { # epoch; a token from an older version counts from the day it was saved
  if [ -f "$TOKEN_USED" ]; then stat -c %Y "$TOKEN_USED"; else stat -c %Y "$TOKEN_FILE"; fi
}
token_expiry() { echo $(($(token_last_used) + 30 * 86400)); }
token_days_left() { echo $((($(token_expiry) - $(date +%s) + 86399) / 86400)); }
token_lapsed() { [ "$(token_expiry)" -le "$(date +%s)" ]; }
renew_on() { timeout -k 2 5 systemctl is-enabled --quiet "${RENEW_UNIT}.timer" 2>/dev/null; }

token_label() {
  local d
  [ -s "$TOKEN_FILE" ] || { echo "Red Hat Token (Not Set)"; return; }
  [ -f "$TOKEN_BAD" ] && { echo "Red Hat Token (Rejected)"; return; }
  token_lapsed && { echo "Red Hat Token (Expired)"; return; }
  d="$(token_days_left)"
  if renew_on && [ "$d" -gt 7 ]; then echo "Red Hat Token (Auto-Renew On)"
  elif [ "$d" = 1 ]; then echo "Red Hat Token (Expires in 1 Day)"
  else echo "Red Hat Token (Expires in $d Days)"; fi
}

renew_enable() {
  cat <<EOF | write_file "/etc/systemd/system/${RENEW_UNIT}.service" || return 1
[Unit]
Description=Keep the saved Red Hat API token active
Wants=network-online.target
After=network-online.target
ConditionPathExists=${TOKEN_FILE}

[Service]
Type=oneshot
ExecStart=${INSTALL_PATH} --renew-token
EOF
  cat <<EOF | write_file "/etc/systemd/system/${RENEW_UNIT}.timer" || return 1
[Unit]
Description=Use the saved Red Hat API token twice a week so it does not expire

[Timer]
OnCalendar=Mon,Thu *-*-* 03:00:00
RandomizedDelaySec=2h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  run systemctl daemon-reload >/dev/null 2>&1 && run systemctl enable --now "${RENEW_UNIT}.timer" >/dev/null 2>&1
}

renew_disable() {
  [ -f "/etc/systemd/system/${RENEW_UNIT}.timer" ] || return 0
  run systemctl disable --now "${RENEW_UNIT}.timer" >/dev/null 2>&1
  run rm -f "/etc/systemd/system/${RENEW_UNIT}.timer" "/etc/systemd/system/${RENEW_UNIT}.service"
  run systemctl daemon-reload >/dev/null 2>&1
}

renew_token() {
  LAST_ERR=""; head1 "Renew Red Hat Token"
  info "Contacting Red Hat (up to a minute on a slow connection)"
  unset RHSM_OFFLINE_TOKEN; RH_ACCESS=""
  if rhsm_login; then
    [ "$DRY_RUN" = 1 ] || ok "Red Hat accepted the token. If unused, it now expires on $(date -d "@$(token_expiry)" +%F)"
    result "Done" "Renew Red Hat Token"
  else result "Failed" "Renew Red Hat Token"; fi
}

RH_API=https://api.access.redhat.com/management/v1
rhsm_get() { # <url>; the access token only ever goes to the Red Hat API host
  [[ "$1" == https://api.access.redhat.com/* ]] || return 1
  rh_request "$1" --config - < <(printf 'header = "Authorization: Bearer %s"\n' "$RH_ACCESS")
}

RH_HREF=""
resolve_rhel() { # <major>
  local minor line="" last=""
  rhsm_login || return 1
  for ((minor = 10; minor >= 0; minor--)); do
    if ! rhsm_get "${RH_API}/images/rhel/$1.${minor}/x86_64"; then last="$(rh_reason)"; continue; fi
    line="$(jq -r --arg v "$1.${minor}" '.body[]? | select(.filename == "rhel-\($v)-x86_64-dvd.iso") | "\(.filename) \(.checksum) \(.downloadHref // "")"' <<<"$RH_BODY" 2>/dev/null | head -1)"
    [ -n "$line" ] && break
  done
  if ! [[ "$line" =~ ^(rhel-[0-9.]+-x86_64-dvd\.iso)\ ([0-9a-f]{64})\ (.*)$ ]]; then
    err "Red Hat lists no RHEL $1 DVD image for this account${last:+ (last answer: $last)}"; return 1
  fi
  R_NAME="${BASH_REMATCH[1]}"; R_SUM="sha256:${BASH_REMATCH[2]}"; RH_HREF="${BASH_REMATCH[3]}"
  R_KEY="$R_SUM"; R_KIND=rhel
  R_URL="(signed link requested at download time)"
}

# Asks for the temporary download link. Red Hat may put it in the body or in a redirect.
rhel_signed_url() {
  local ask link why=""
  rhsm_login || return 1
  for ask in "${RH_API}/images/${R_SUM#*:}/download" "$RH_HREF"; do
    [ -n "$ask" ] || continue
    if rhsm_get "$ask"; then
      link="$(jq -r '.body.href? // .href? // empty' <<<"$RH_BODY" 2>/dev/null)"
      [ -n "$link" ] || link="$RH_LOC"
      link="${link/#http:/https:}"
      if [[ "$link" == https://* ]]; then R_URL="$link"; return 0; fi
    fi
    [ -n "$why" ] || why="$(rh_reason)"
  done
  err "Your token works, but Red Hat would not give a download link for ${R_NAME} (${why})"
  return 1
}

# Fetches one byte from the signed link, which proves the download will start
rhel_probe() {
  local code
  code="$(curl --disable --silent --location --proto '=https' --proto-redir '=https' --connect-timeout 20 --max-time 30 \
    --range 0-0 --max-filesize 1048576 --output /dev/null --write-out '%{http_code}' -- "$R_URL")"
  [ "$code" = 206 ] || { err "The download server refused ${R_NAME} (HTTP ${code})"; return 1; }
}

# Checks every step of a RHEL download without downloading an image
check_redhat() {
  local token major
  LAST_ERR=""; head1 "Red Hat Access Test"
  RH_ACCESS=""
  if ! token="$(rhsm_token)"; then
    err "No Red Hat token is saved"; result "Failed" "Token Saved"; return 1
  fi
  if [[ "$token" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]]; then
    ok "Token is saved and has the expected shape (${#token} characters)"
  else
    warn "Token is saved (${#token} characters) but does not have the usual three parts separated by dots"
  fi
  info "Contacting Red Hat (up to a minute on a slow connection)"
  if ! rhsm_login; then result "Failed" "Sign In with Token"; return 1; fi
  ok "Red Hat accepted the token"; result "Done" "Sign In with Token"
  for major in 10 9 8; do
    LAST_ERR=""; reset_r
    if resolve_rhel "$major" && ok "Found ${R_NAME}" && rhel_signed_url && rhel_probe; then
      ok "${R_NAME} can be downloaded"; result "Done" "RHEL $major Download Access"
    else result "Failed" "RHEL $major Download Access"; fi
  done
}

resolve_rhel8()  { resolve_rhel 8; }
resolve_rhel9()  { resolve_rhel 9; }
resolve_rhel10() { resolve_rhel 10; }

# --- Windows Server: links on Microsoft's public Evaluation Center pages ---

resolve_winserver() { # <year> <known fwlink id>
  local page link
  page="$(fetch -- "https://www.microsoft.com/en-us/evalcenter/download-windows-server-$1" \
    | grep -oiE 'https://go\.microsoft\.com/fwlink/(p/)?\?linkid=[0-9]+(&amp;|&)clcid=0x409(&amp;|&)culture=en-us(&amp;|&)country=us' \
    | sed 's/&amp;/\&/g' | sort -u | head -16)"
  while IFS= read -r link; do
    [ -n "$link" ] && head_url "$link" || continue
    if [[ "$H_URL" =~ ^https://[a-z0-9.-]+\.microsoft\.com/ && "${H_URL,,}" == *"_x64fre_en-us.iso" ]]; then
      R_URL="$H_URL"; R_SIZE="$H_SIZE"; R_KEY="${H_URL}|${H_SIZE}"
      R_NAME="WinServer$1_Eval_$(basename "$H_URL" | cut -d. -f1,2)_en-us_x64.iso"
      return 0
    fi
  done < <(printf 'https://go.microsoft.com/fwlink/?linkid=%s&clcid=0x409&culture=en-us&country=us\n%s\n' "$2" "$page")
  return 1
}
resolve_ws2025() { resolve_winserver 2025 2345730; }
resolve_ws2022() { resolve_winserver 2022 2195280; }

# --- Windows 11: the catalogue Microsoft's Media Creation Tool uses ---

resolve_win11() {
  local dir response digest esd build
  need_pkgs cabextract jq || return 1
  command -v cabextract >/dev/null || { err "cabextract is needed to read the Windows catalogue"; return 1; }
  dir="$(mktemp -d)" || return 1
  # Microsoft's metadata service chains to this public Microsoft root, which Debian does not ship
  ms_root_ca >"$dir/ca.pem"
  response="$(curl --disable --silent --fail --max-filesize 100K --max-time 60 --proto '=https' --cacert "$dir/ca.pem" \
    --header 'Content-Type: application/json' \
    --data '{"Products":"PN=Windows.Products.Cab.amd64&V=0.0.0.0","DeviceAttributes":"DUScan=1;OSVersion=10.0.26100.1"}' \
    -- https://fe3.delivery.mp.microsoft.com/UpdateMetadataService/updates/search/v1/bydeviceinfo)"
  digest="$(jq -r '.[0].FileLocations[0].Digest // empty' <<<"$response" 2>/dev/null | base64 -d 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  # The cab itself is served over plain HTTP, so the digest from the TLS service is what makes it trustworthy
  if [ ${#digest} -ne 64 ] \
    || ! curl --disable --silent --fail --max-filesize 2M --max-time 60 --proto '=http,https' --output "$dir/products.cab" \
      -- "$(jq -r '.[0].FileLocations[0].Url' <<<"$response")" \
    || ! verify_sum "$dir/products.cab" "sha256:$digest" \
    || ! cabextract -q -F products.xml -d "$dir" "$dir/products.cab" 2>/dev/null; then
    rm -rf "$dir"; err "Could not read Microsoft's Windows 11 catalogue"; return 1
  fi
  parse_products "$dir/products.xml" "$WIN_LANG"; rm -rf "$dir"
  esd="$(basename "$R_URL")"
  # Everything from the catalogue is checked before it is used in a name or in arithmetic
  if ! [[ "$R_SIZE" =~ ^[0-9]+$ && "$R_SUM" =~ ^sha(1:[0-9a-fA-F]{40}|256:[0-9a-fA-F]{64})$ \
    && "$esd" =~ ^[A-Za-z0-9._-]+\.esd$ && "$R_URL" =~ ^https?://[a-z0-9.-]+\.microsoft\.com/ ]]; then
    err "No Windows 11 Pro x64 image for language '${WIN_LANG}' in the catalogue"; return 1
  fi
  build="$(cut -d. -f1,2 <<<"$esd")"
  if [[ "$esd" =~ \.([0-9]{2}h[12])_ ]]; then build="${BASH_REMATCH[1]^^}_${build}"; fi
  R_NAME="Win11_${build}_Pro_${WIN_LANG}_x64.iso"; R_KEY="$R_SUM"; R_KIND=esd
}

parse_products() { # <products.xml> <language>
  read -r R_URL R_SIZE R_SUM < <(awk -v lang="$2" '
    function val(t) { sub("^[^>]*>", "", t); sub("<.*$", "", t); return t }
    { sub(/\r$/, "") }
    /<File id/        { l=e=a=s=h=p="" }
    /<LanguageCode>/  { l=val($0) }
    /<Edition>/       { e=val($0) }
    /<Architecture>/  { a=val($0) }
    /<Size>/          { s=val($0) }
    /<Sha1>/          { h="sha1:" val($0) }
    /<Sha256>/        { h="sha256:" val($0) }
    /<FilePath>/      { p=val($0) }
    /<\/File>/ && l==lang && e=="Professional" && a=="x64" { print p, s, h; exit }' "$1")
}

ms_root_ca() {
  cat <<'EOF'
-----BEGIN CERTIFICATE-----
MIIF7TCCA9WgAwIBAgIQP4vItfyfspZDtWnWbELhRDANBgkqhkiG9w0BAQsFADCB
iDELMAkGA1UEBhMCVVMxEzARBgNVBAgTCldhc2hpbmd0b24xEDAOBgNVBAcTB1Jl
ZG1vbmQxHjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjEyMDAGA1UEAxMp
TWljcm9zb2Z0IFJvb3QgQ2VydGlmaWNhdGUgQXV0aG9yaXR5IDIwMTEwHhcNMTEw
MzIyMjIwNTI4WhcNMzYwMzIyMjIxMzA0WjCBiDELMAkGA1UEBhMCVVMxEzARBgNV
BAgTCldhc2hpbmd0b24xEDAOBgNVBAcTB1JlZG1vbmQxHjAcBgNVBAoTFU1pY3Jv
c29mdCBDb3Jwb3JhdGlvbjEyMDAGA1UEAxMpTWljcm9zb2Z0IFJvb3QgQ2VydGlm
aWNhdGUgQXV0aG9yaXR5IDIwMTEwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIK
AoICAQCygEGqNThNE3IyaCJNuLLx/9VSvGzH9dJKjDbu0cJcfoyKrq8TKG/Ac+M6
ztAlqFo6be+ouFmrEyNozQwph9FvgFyPRH9dkAFSWKxRxV8qh9zc2AodwQO5e7BW
6KPeZGHCnvjzfLnsDbVU/ky2ZU+I8JxImQxCCwl8MVkXeQZ4KI2JOkwDJb5xalwL
54RgpJki49KvhKSn+9GY7Qyp3pSJ4Q6g3MDOmT3qCFK7VnnkH4S6Hri0xElcTzFL
h93dBWcmmYDgcRGjuKVB4qRTufcyKYMME782XgSzS0NHL2vikR7TmE/dQgfI6B0S
/Jmpaz6SfsjWaTr8ZL22CZ3K/QwLopt3YEsDlKQwaRLWQi3BQUzK3Kr9j1uDRprZ
/LHR47PJf0h6zSTwQY9cdNCssBAgBkm3xy0hyFfj0IbzA2j70M5xwYmZSmQBbP3s
MJHPQTySx+W6hh1hhMdfgzlirrSSL0fzC/hV66AfWdC7dJse0Hbm8ukG1xDo+mTe
acY1logC8Ea4PyeZb8txiSk190gWAjWP1Xl8TQLPX+uKg09FcYj5qQ1OcunCnAfP
SRtOBA5jUYxe2ADBVSy2xuDCZU7JNDn1nLPEfuhhbhNfFcRf2X7tHc7uROzLLoax
7Dj2cO2rXBPB2Q8Nx4CyVe0096yb5MPa50c8prWPMd/FS6/r8QIDAQABo1EwTzAL
BgNVHQ8EBAMCAYYwDwYDVR0TAQH/BAUwAwEB/zAdBgNVHQ4EFgQUci06AjGQQ7kU
BU7h6qfHMdEjiTQwEAYJKwYBBAGCNxUBBAMCAQAwDQYJKoZIhvcNAQELBQADggIB
AH9yzw+3xRXbm8BJyiZb/p4T5tPw0tuXX/JLP02zrhmu7deXoKzvqTqjwkGw5biR
nhOBJAPmCf0/V0A5ISRW0RAvS0CpNoZLtFNXmvvxfomPEf4YbFGq6O0JlbXlccmh
6Yd1phV/yX43VF50k8XDZ8wNT2uoFwxtCJJ+i92Bqi1wIcM9BhS7vyRep4TXPw8h
Ir1LAAbblxzYXtTFC1yHblCk6MM4pPvLLMWSZpuFXst6bJN8gClYW1e1QGm6CHmm
ZGIVnYeWRbVmIyADixxzoNOieTPgUFmG2y/lAiXqcyqfABTINseSO+lOAOzYVgm5
M0kS0lQLAausR7aRKX1MtHWAUgHoyoL2n8ysnI8X6i8msKtyrAv+nlEex0NVZ09R
s1fWtuzuUrc66U7h14GIvE+OdbtLqPA1qibUZ2dJsnBMO5PcHd94kIZysjik0dyS
TclY6ysSXNQ7roxrsIPlAT/4CTL2kzU0Iq/dNw13CYArzUgA8YyZGUcFAenRv9FO
0OYoQzeZpApKCNmacXPSqs0xE2N2oTdvkjgefRI8ZjLny23h/FKJ3crWZgWalmG+
oijHHKOnNlA8OqTfSm7mhzvO6/DggTedEzxSjr25HTTGHdUKaj2YKXCMiSrRq4IQ
SB/c9O+lxbtVGjhjhE63bK2VVOxlIhBJF7jAHscPrFRH
-----END CERTIFICATE-----
EOF
}

# ---------------------------------------------------------- Windows builds ----

make_work() { # <bytes needed for work> <bytes needed for the ISO>
  local base
  for base in /var/tmp "$ISO_DIR"; do
    local want="$1"
    [ "$(stat -c %d "$base")" = "$(stat -c %d "$ISO_DIR")" ] && want=$(($1 + $2))
    if [ "$(free_kib "$base")" -ge $((want / 1024 + 1048576)) ]; then
      WORK="$(mktemp -d "${base}/.${APP}.XXXXXX")" && return 0
    fi
  done
  err "Building the Windows ISO needs about $((($1 + $2) / 1073741824 + 1)) GiB free in /var/tmp or on ${STORAGE}"
  return 1
}

drop_work() {
  local m
  for m in "${MOUNTS[@]}"; do umount "$m" || return 1; done
  MOUNTS=()
  [ -n "$WORK" ] && rm -rf --one-file-system "$WORK"; WORK=""
}

mount_iso() { # <iso> <dir> <fs>
  mkdir -p "$2" && mount -t "$3" -o loop,ro "$1" "$2" || { err "Could not mount $(basename "$1")"; return 1; }
  MOUNTS+=("$2")
}

udf_supported() { grep -qw udf /proc/filesystems || { modprobe udf 2>/dev/null && grep -qw udf /proc/filesystems; }; }

# master_iso <output> <graft point>... ; bootable on BIOS and UEFI, UDF because install.wim can exceed 4 GiB
master_iso() {
  local out="$1"; shift
  genisoimage -quiet -iso-level 4 -udf -allow-limited-size -D -N -relaxed-filenames -joliet-long -V CCCOMA_X64FRE_EN-US_DV9 \
    -b boot/etfsboot.com -no-emul-boot -boot-load-size 8 \
    -eltorito-alt-boot -e efi/microsoft/boot/efisys.bin -no-emul-boot \
    -o "$out" -graft-points "$@" 2>&1 | grep -viE 'warning|^$' >&2
  [ "${PIPESTATUS[0]}" -eq 0 ] && looks_like_iso "$out"
}

build_win11() { # <esd> <final iso path>
  local esd="$1" tree="$WORK/tree" index part
  part="$(dirname "$2")/.$(basename "$2").part"
  info "Extracting the setup files"
  wimlib-imagex apply "$esd" 1 "$tree" --no-acls >/dev/null || return 1
  # Image 1 is the setup media, 2 is Windows PE, 3 is Windows Setup, then the editions
  info "Building boot.wim and install.wim (a few minutes)"
  wimlib-imagex export "$esd" 2 "$tree/sources/boot.wim" --compress=LZX >/dev/null || return 1
  wimlib-imagex export "$esd" 3 "$tree/sources/boot.wim" --compress=LZX --boot >/dev/null || return 1
  index="$(wimlib-imagex info "$esd" | awk '/^Index:/{i=$2} /^Edition ID:/ && $3=="Professional"{print i; exit}')"
  [ -n "$index" ] || { err "Windows 11 Pro was not found in the image"; return 1; }
  # install.wim rather than install.esd, so SCCM and DISM can import it directly
  wimlib-imagex export "$esd" "$index" "$tree/sources/install.wim" --compress=LZX >/dev/null || return 1
  rm -f "$esd"
  info "Writing the ISO"
  if master_iso "$part" "$tree/"; then mv -f "$part" "$2"; else rm -f "$part"; return 1; fi
}

inject_name() { echo "${1%.iso}_virtio.iso"; }

# Builds a second ISO from the plain one, with the VirtIO storage and network drivers in the
# $WinPEDriver$ folder that Windows Setup scans at start. The plain ISO is not changed.
inject_virtio() {
  local win vio key out part d old size z rc=0 args=()
  pick_storage || return 1
  LAST_ERR=""; head1 "Windows 11 with VirtIO Drivers"
  if [ "$DRY_RUN" = 1 ]; then echo "    [dry run] build a second Windows 11 ISO that includes the VirtIO drivers"; result "Dry run" "Windows 11 with VirtIO Drivers"; return 0; fi
  for d in virtio win11; do
    tracked "$d" || get_iso "$d" || return 1
  done
  win="$(state_get win11 file)"; vio="$(state_get virtio file)"
  key="$(state_get win11 key)+$(state_get virtio key)"; out="$(inject_name "$win")"
  if [ "$(state_get win11virtio key)" = "$key" ] && [ -f "${ISO_DIR}/$out" ]; then
    ok "$out is already current"; result "Current" "$out"; return 0
  fi
  need_pkgs genisoimage || return 1
  need_space "$ISO_DIR" $(($(stat -c %s "${ISO_DIR}/$win") + 104857600)) || return 1
  need_pkgs 7zip || return 1
  z="$(command -v 7z || command -v 7zz)" || { err "7zip is not installed"; return 1; }
  # Windows media must be read as UDF. Without kernel support it is unpacked instead of mounted
  if udf_supported; then
    make_work 1073741824 0 && mount_iso "${ISO_DIR}/$win" "$WORK/win" udf || rc=1
  else
    size="$(stat -c %s "${ISO_DIR}/$win")"
    make_work $((size + 1073741824)) "$size" && info "Unpacking $win" \
      && "$z" x -y -tudf -o"$WORK/win" "${ISO_DIR}/$win" >/dev/null || rc=1
  fi
  if [ "$rc" = 0 ]; then
    "$z" x -y -o"$WORK/vio" "${ISO_DIR}/$vio" vioscsi/w11/amd64 viostor/w11/amd64 NetKVM/w11/amd64 \
      virtio-win-guest-tools.exe >/dev/null || rc=1
  fi
  if [ "$rc" != 0 ]; then
    err "Could not read the source ISOs"; drop_work; result "Failed" "Windows 11 with VirtIO Drivers"; return 1
  fi
  # Only boot-critical drivers: loading more in Windows PE is known to make Setup fail
  for d in vioscsi viostor NetKVM; do
    compgen -G "$WORK/vio/$d/w11/amd64/*.inf" >/dev/null \
      || { err "The VirtIO ISO has no Windows 11 $d driver"; drop_work; result "Failed" "Windows 11 with VirtIO Drivers"; return 1; }
    args+=("\$WinPEDriver\$/$d/=$WORK/vio/$d/w11/amd64/")
  done
  [ -f "$WORK/vio/virtio-win-guest-tools.exe" ] && args+=("virtio/virtio-win-guest-tools.exe=$WORK/vio/virtio-win-guest-tools.exe")
  part="${ISO_DIR}/.${out}.part"
  info "Writing $out"
  if master_iso "$part" "$WORK/win/" "${args[@]}"; then
    old="$(state_get win11virtio file)"
    mv -f "$part" "${ISO_DIR}/$out" && state_set win11virtio "$out" "$key"
    drop_work
    ok "$out is ready"; result "Done" "$out"
    [ -n "$old" ] && [ "$old" != "$out" ] && remove_old "$old"
    return 0
  fi
  rm -f "$part"; drop_work; err "Could not build $out"; result "Failed" "Windows 11 with VirtIO Drivers"; return 1
}

# ------------------------------------------------------------- ISO workflow ----

get_iso() { # <id>
  local id="$1" old dest tmp rc=0
  LAST_ERR=""; head1 "$(label_of "$id")"
  reset_r
  if ! "resolve_$id" || [ -z "$R_URL" ] || ! [[ "$R_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*\.iso$ ]]; then
    [ -n "$LAST_ERR" ] || err "Could not find a current download"
    result "Failed" "$(label_of "$id")"; return 1
  fi
  dest="${ISO_DIR}/${R_NAME}"
  if [ "$DRY_RUN" = 1 ]; then
    echo "    [dry run] ${R_NAME} from ${R_URL}"; result "Dry run" "$R_NAME"; return 0
  fi
  old="$(state_get "$id" file)"
  if [ -f "$dest" ] && [ "$(state_get "$id" key)" = "$R_KEY" ]; then
    ok "${R_NAME} is already current"; result "Current" "$R_NAME"; return 0
  fi
  # A matching file that was put there by hand is adopted instead of downloaded again
  if [ -f "$dest" ] && [[ "$R_KIND" != @(gz|bz2|esd) ]] && [ -n "$R_SUM" ] && verify_sum "$dest" "$R_SUM"; then
    state_set "$id" "$R_NAME" "$R_KEY"; ok "${R_NAME} was already there and matches"; result "Current" "$R_NAME"; return 0
  fi

  case "$R_KIND" in
    iso)
      info "$R_NAME"
      download "$R_URL" "$dest.new" "$R_SUM" "$R_SIZE" "$R_KEY" || rc=1 ;;
    rhel)
      info "$R_NAME"
      rhel_signed_url && head_url_quiet && download "$R_URL" "$dest.new" "$R_SUM" "$R_SIZE" "$R_KEY" || rc=1 ;;
    gz)
      info "$R_NAME"
      tmp="${ISO_DIR}/.${R_NAME}.gz"
      if download "$R_URL" "$tmp" "$R_SUM" "$R_SIZE" "$R_KEY" && need_space "$ISO_DIR" $(($(stat -c %s "$tmp") * 2)); then
        gunzip -c "$tmp" >"$dest.new" || rc=1
      else rc=1; fi
      rm -f "$tmp" ;;
    bz2)
      info "$R_NAME"
      tmp="${ISO_DIR}/.${R_NAME}.bz2"
      # The image unpacks to between four and five times its download size
      if need_pkgs bzip2 && download "$R_URL" "$tmp" "$R_SUM" "$R_SIZE" "$R_KEY" \
        && need_space "$ISO_DIR" $(($(stat -c %s "$tmp") * 5)); then
        info "Unpacking"
        bunzip2 -c "$tmp" >"$dest.new" || { err "Could not unpack $R_NAME"; rc=1; }
      else rc=1; fi
      rm -f "$tmp" ;;
    esd)
      need_pkgs wimtools genisoimage || rc=1
      # The ESD is kept beside the ISOs while downloading, so an interrupted run can resume
      tmp="${ISO_DIR}/.$(basename "$R_URL")"
      if [ "$rc" = 0 ] && need_space "$ISO_DIR" $((R_SIZE * 2)) \
        && download "$R_URL" "$tmp" "$R_SUM" "$R_SIZE" "$R_KEY" http \
        && make_work $((R_SIZE * 5 / 4)) $((R_SIZE * 5 / 4)); then
        build_win11 "$tmp" "$dest.new" || rc=1
        drop_work
      else rc=1; fi
      [ "$rc" = 0 ] && rm -f "$tmp" ;;
  esac
  if [ "$rc" = 0 ] && ! looks_like_iso "$dest.new"; then err "The result is not a valid ISO image"; rc=1; fi
  if [ "$rc" != 0 ]; then rm -f "$dest.new"; result "Failed" "$R_NAME"; return 1; fi

  mv -f "$dest.new" "$dest" && state_set "$id" "$R_NAME" "$R_KEY"
  ok "${R_NAME} is ready in ${STORAGE}"; result "Done" "$R_NAME"
  [ -n "$old" ] && [ "$old" != "$R_NAME" ] && remove_old "$old"
  return 0
}

head_url_quiet() { local s; head_url "$R_URL" && s="$H_SIZE" && R_SIZE="$s"; return 0; }

label_of() { local e; for e in "${CATALOG[@]}"; do [ "${e%%|*}" = "$1" ] && { e="${e#*|}"; echo "${e%%|*}"; return; }; done; echo "$1"; }
# --- CPU support: some systems cannot start at all on older processors ---

cpu_level() { # x86-64 feature level of this node, 1 to 3; 9 when it cannot be read, so nothing is blocked
  local flags f level=1
  flags=" $(sed -n 's/^flags[[:space:]]*: //p' /proc/cpuinfo | head -1) "
  [ "$flags" != "  " ] || { echo 9; return; }
  for f in cx16 lahf_lm popcnt sse4_1 sse4_2 ssse3; do [[ "$flags" == *" $f "* ]] || { echo "$level"; return; }; done
  level=2
  for f in avx avx2 bmi1 bmi2 f16c fma abm movbe xsave; do [[ "$flags" == *" $f "* ]] || { echo "$level"; return; }; done
  echo 3
}

iso_level() { # level each system needs
  case "$1" in
    rhel10 | rocky10) echo 3 ;;
    rhel9 | rocky9 | win11 | win11virtio | ws2025) echo 2 ;;
    *) echo 1 ;;
  esac
}

iso_blocked() { # prints why an image cannot be used on this node, or nothing
  [ "$ANY_CPU" = 0 ] && [ "$(cpu_level)" -lt "$(iso_level "$1")" ] && echo "Needs a Newer CPU"
  return 0
}

valid_id() { local e; for e in "${CATALOG[@]}"; do [ "${e%%|*}" = "$1" ] && return 0; done; return 1; }

refresh_isos() {
  local e id any=0
  pick_storage || return 1
  forget_deleted
  [ "$DRY_RUN" = 1 ] || sweep_stale
  for e in "${CATALOG[@]}"; do
    id="${e%%|*}"; tracked "$id" || continue
    any=1
    if [ -n "$(iso_blocked "$id")" ]; then
      warn "$(label_of "$id") was not refreshed: this node's CPU cannot run it"
      result "Skipped" "$(label_of "$id") (Needs a Newer CPU)"; continue
    fi
    get_iso "$id"
  done
  if tracked win11virtio; then
    any=1
    # Rebuilding needs both source ISOs. If one was deleted on purpose, it is not downloaded again
    if tracked win11 && tracked virtio; then inject_virtio
    else result "Skipped" "Windows 11 with VirtIO Drivers (a source ISO was deleted)"; fi
  fi
  if [ "$any" = 0 ]; then warn "Nothing to refresh: ${STORAGE} has no ISOs downloaded with this tool"; return 0; fi
}

# ----------------------------------------------------------- updating itself ----

valid_repo() { [[ "$1" =~ ^[A-Za-z0-9_-]+/[A-Za-z0-9._-]+(@[A-Za-z0-9._/-]+)?$ && "$1" != *..* ]]; }

script_version() { sed -n 's/^VERSION="\([0-9][0-9.]*\)"$/\1/p' "$1" | head -1; }

# Printable text only: this comes from the internet and is shown in the terminal
clean_text() { tr -d '\r' | tr -cd '\n[:print:]' | sed 's/\\/\//g' | cut -c1-68; }

gh_get() { # <path>; sets GH_BODY and GH_CODE
  local tmp
  tmp="$(mktemp)" || return 1
  GH_CODE="$(curl --disable --silent --location --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 25 \
    --retry 1 --header 'Accept: application/vnd.github+json' --output "$tmp" --write-out '%{http_code}' -- "https://api.github.com/repos/$1")"
  GH_BODY="$(tr -d '\0' <"$tmp")"; rm -f "$tmp"
  [ "$GH_CODE" = 200 ]
}

# Finds the newest published copy and checks it. Sets NEW_FILE, NEW_VERSION, NEW_FROM and NEW_NOTES.
# Order: a branch named in the setting, else the latest release, else the highest tag, else the default branch.
find_update() {
  local repo ref="" sha path=""
  NEW_FILE=""; NEW_VERSION=""; NEW_FROM=""; NEW_NOTES=""; LAST_ERR=""
  need_pkgs jq || return 1
  repo="$UPDATE_REPO"
  valid_repo "$repo" || { err "UPDATE_REPO in the script is not in the form owner/name"; return 1; }
  if [[ "$repo" == *@* ]]; then ref="${repo#*@}"; repo="${repo%%@*}"; NEW_FROM="branch $ref"; fi
  if ! gh_get "$repo"; then
    case "$GH_CODE" in
      404) err "GitHub has no public repository named ${repo}. Private repositories are not supported" ;;
      403 | 429) err "GitHub is limiting requests from this network. Try again in an hour" ;;
      *) err "Could not reach GitHub (HTTP ${GH_CODE})" ;;
    esac
    return 1
  fi
  if [ -z "$ref" ]; then
    local default; default="$(jq -r '.default_branch // empty' <<<"$GH_BODY")"
    if gh_get "${repo}/releases/latest"; then
      ref="$(jq -r '.tag_name // empty' <<<"$GH_BODY")"; NEW_FROM="release $ref"
      NEW_NOTES="$(jq -r '.body // empty' <<<"$GH_BODY" | clean_text | grep -v '^ *$' | head -8)"
    fi
    if [ -z "$ref" ] && gh_get "${repo}/tags?per_page=100"; then
      ref="$(jq -r '.[].name' <<<"$GH_BODY" | grep -E '^v?[0-9]+(\.[0-9]+)*$' | sed 's/^v\(.*\)/\1 v\1/; t; s/.*/& &/' | sort -V | tail -1 | cut -d' ' -f2)"
      [ -z "$ref" ] || NEW_FROM="tag $ref"
    fi
    if [ -z "$ref" ]; then ref="$default"; NEW_FROM="branch $ref"; fi
  fi
  [[ "$ref" =~ ^[A-Za-z0-9._/-]+$ ]] || { err "Could not work out which version to use"; return 1; }
  # A commit id is used for the download, because GitHub can serve an old copy of a branch for a few minutes
  gh_get "${repo}/commits/${ref}" && sha="$(jq -r '.sha // empty' <<<"$GH_BODY")"
  [[ "${sha:-}" =~ ^[0-9a-f]{40}$ ]] || { err "GitHub could not find ${NEW_FROM} in ${repo}"; return 1; }
  gh_get "${repo}/git/trees/${sha}?recursive=1" \
    && path="$(jq -r --arg n "${APP}.sh" '[.tree[]? | select(.type == "blob" and (.path == $n or (.path | endswith("/" + $n)))) | .path] | sort_by(length) | .[0] // empty' <<<"$GH_BODY")"
  [[ "$path" =~ ^[A-Za-z0-9._/-]+$ ]] || { err "${repo} (${NEW_FROM}) does not contain ${APP}.sh"; return 1; }
  if [ -z "$NEW_NOTES" ] && gh_get "${repo}/commits?sha=${sha}&path=${path}&per_page=6"; then
    NEW_NOTES="$(jq -r '.[].commit.message | split("\n")[0]' <<<"$GH_BODY" | clean_text | sed 's/^/- /')"
  fi

  NEW_FILE="$(mktemp)" || return 1
  if ! fetch --output "$NEW_FILE" -- "https://raw.githubusercontent.com/${repo}/${sha}/${path}"; then
    drop_update; err "Could not download ${path} from GitHub"; return 1
  fi
  NEW_VERSION="$(script_version "$NEW_FILE")"
  # Catches a cut-off download, an error page or the wrong file before anything is replaced
  if [ -z "$NEW_VERSION" ] || ! grep -qx "APP=\"${APP}\"" "$NEW_FILE" || [ "$(grep -v '^[[:space:]]*$' "$NEW_FILE" | tail -1)" != 'main "$@"' ] \
    || ! bash -n "$NEW_FILE" 2>/dev/null; then
    drop_update; err "The file on GitHub is incomplete or is not a working copy of ${APP}"; return 1
  fi
}
drop_update() { [ -z "$NEW_FILE" ] || rm -f "$NEW_FILE"; NEW_FILE=""; }

update_state() { # newer, same, changed or older, compared with the running version
  if [ "$NEW_VERSION" = "$VERSION" ]; then
    if [ "$(cat "$NEW_FILE")" = "$(cat "$INSTALL_PATH" 2>/dev/null)" ]; then echo same; else echo changed; fi
  elif [ "$(printf '%s\n%s\n' "$VERSION" "$NEW_VERSION" | sort -V | tail -1)" = "$NEW_VERSION" ]; then echo newer
  else echo older; fi
}

replace_self() { # <file>; keeps the running copy so it can be brought back
  if [ -f "$INSTALL_PATH" ]; then run cp -a "$INSTALL_PATH" "$PREVIOUS" || return 1; fi
  write_file "$INSTALL_PATH" 755 <"$1"
}

restart_self() {
  local args=()
  [ "$ANY_CPU" = 0 ] || args+=(--any-cpu)
  [ "$DRY_RUN" = 0 ] || return 0
  exec "$INSTALL_PATH" "${args[@]}"
}

task_self_update() { # command line version; $1 = check or install
  LAST_ERR=""; head1 "Update This Tool"
  find_update || { result "Failed" "Update This Tool"; return 1; }
  case "$(update_state)" in
    same) ok "Version ${VERSION} is current (${NEW_FROM})"; result "Current" "${APP} ${VERSION}" ;;
    older) ok "Version ${VERSION} is newer than GitHub's ${NEW_VERSION} (${NEW_FROM})"; result "Current" "${APP} ${VERSION}" ;;
    changed) warn "GitHub has a different copy with the same version number, ${VERSION} (${NEW_FROM}). Use the menu to install it"
      result "Changed" "${APP} ${VERSION} (same number, different file)" ;;
    newer)
      if [ "$1" = check ]; then result "Available" "${APP} ${NEW_VERSION}, installed: ${VERSION}"
      elif replace_self "$NEW_FILE"; then ok "Updated from ${VERSION} to ${NEW_VERSION}"; result "Done" "${APP} ${NEW_VERSION}"
      else err "Could not write ${INSTALL_PATH}"; result "Failed" "Update This Tool"; fi ;;
  esac
  drop_update
}

check_for_update() {
  local text state
  clear; info "Checking GitHub (up to a minute on a slow connection)"
  if ! find_update 2>/dev/null; then msg "Update This Tool" "$LAST_ERR"; return 0; fi
  state="$(update_state)"
  text="Installed:  ${VERSION}\nOn GitHub:  ${NEW_VERSION} (${NEW_FROM})\n\n"
  case "$state" in
    same) msg "Update This Tool" "${text}You have the newest version."; drop_update; return 0 ;;
    older) msg "Update This Tool" "${text}Your copy is newer than the one on GitHub, so nothing was changed."; drop_update; return 0 ;;
    changed) text+="The version number is the same, but the file is different.\n\n" ;;
  esac
  [ -z "$NEW_NOTES" ] || text+="Recent changes:\n${NEW_NOTES}\n\n"
  if ! wt --title "Update This Tool" --yesno "${text}Install it now? The menu restarts, and your settings are kept." 22 74; then drop_update; return 0; fi
  if replace_self "$NEW_FILE"; then
    drop_update; log "OK    Updated from ${VERSION} to ${NEW_VERSION}"
    msg "Update This Tool" "Version ${NEW_VERSION} is installed." 8
    restart_self
  else drop_update; msg "Update This Tool" "The new version could not be written to ${INSTALL_PATH}."; fi
}

menu_update() {
  local pick prev="" rows=() tmp
  [ ! -f "$PREVIOUS" ] || prev="$(script_version "$PREVIOUS")"
  rows=(check "Check for Updates")
  [ -z "$prev" ] || rows+=(back "Go Back to Version ${prev}")
  pick="$(wt --title "Update This Tool" --notags --cancel-button "Back" --menu \
    "Installed version:  ${VERSION}\nUpdate source:      ${UPDATE_REPO}" 13 66 2 "${rows[@]}")" || return 0
  case "$pick" in
    check) check_for_update ;;
    back)
      wt --title "Go Back" --yesno "Replace version ${VERSION} with ${prev}? You can switch back the same way." 9 66 || return 0
      tmp="$(mktemp)" && cp "$PREVIOUS" "$tmp" || return 0
      if replace_self "$tmp"; then rm -f "$tmp"; log "OK    Went back from ${VERSION} to ${prev}"; restart_self
      else rm -f "$tmp"; msg "Go Back" "Version ${prev} could not be restored."; fi ;;
  esac
}

# --------------------------------------------------------- managing the ISOs ----

human() { awk -v b="$1" 'BEGIN { if (b >= 1073741824) printf "%.1f GiB", b/1073741824; else printf "%.0f MiB", b/1048576 }'; }

shorten() { # <text> <width>; cuts the middle, because both ends of an ISO name matter
  local t="$1" w="$2" a b
  [ ${#t} -gt "$w" ] || { echo "$t"; return; }
  b=$((w / 2 - 1)); a=$((w - b - 2)); echo "${t:0:a}..${t: -b}"
}

downloaded_here() { grep -qsxF -- "file=$1" "${STATE_DIR}/${STORAGE}"/*; }

# Remains of downloads this tool did not finish. An hour's grace protects another node that
# may be downloading to the same shared storage right now.
unfinished_files() {
  find "$ISO_DIR" -maxdepth 1 -type f -mmin +60 \( -name '*.iso.new' -o -name '.*.iso.new.part' -o -name '.*.iso.new.part.key' \
    -o -name '.*.iso.gz' -o -name '..*.iso.gz.part' -o -name '..*.iso.gz.part.key' \
    -o -name '.*.iso.bz2' -o -name '..*.iso.bz2.part' -o -name '..*.iso.bz2.part.key' \
    -o -name '.*.esd' -o -name '..*.esd.part' -o -name '..*.esd.part.key' -o -name '.*_virtio.iso.part' \) -print0 2>/dev/null
}

delete_iso() { # <file name>
  local used rec
  [[ "$1" != */* && -f "${ISO_DIR}/$1" ]] || { result "Skipped" "$1 (already gone)"; return 0; }
  # Checked again here, as a guest may have been changed while the menu was open
  used="$(iso_in_use "$1")"
  if [ -n "$used" ]; then warn "$1 is attached to guest ${used}, so it was kept"; result "Kept" "$1 (used by guest ${used})"; return 0; fi
  if ! run rm -f -- "${ISO_DIR}/$1"; then LAST_ERR=""; err "Could not delete $1"; result "Failed" "$1"; return 1; fi
  if [ "$DRY_RUN" = 0 ]; then
    while IFS= read -r rec; do rm -f "$rec"; done < <(grep -lsxF -- "file=$1" "${STATE_DIR}/${STORAGE}"/*)
  fi
  ok "Deleted $1"; result "Deleted" "$1"
}

menu_manage() {
  local names=() rows=() left=() scroll=() f name size used text blocked n i pick chosen total width cols lines list type leftsize
  while true; do
    pick_storage || { msg "Manage ISO Images" "No usable ISO storage."; return 0; }
    forget_deleted
    names=(); rows=(); left=(); blocked=""; n=0; total=0; leftsize=0
    cols="$(tput cols 2>/dev/null)"; [[ "$cols" =~ ^[0-9]+$ ]] || cols=80
    width=$((cols - 4)); [ "$width" -le 104 ] || width=104; [ "$width" -ge 74 ] || width=74
    for f in "$ISO_DIR"/*.iso "$ISO_DIR"/*.ISO "$ISO_DIR"/*.img; do
      [ -f "$f" ] || continue
      name="$(basename "$f")"; size="$(stat -c %s "$f")"; total=$((total + size))
      used="$(iso_in_use "$name")"
      if [ -n "$used" ]; then
        blocked+="$(printf "%-$((width - 34))s %9s  Guest %s" "$(shorten "$name" $((width - 34)))" "$(human "$size")" "$(shorten "$used" 14)")"$'\n'; n=$((n + 1))
      else
        rows+=("${#names[@]}" "$(printf "%-$((width - 34))s %9s  %-10s" "$(shorten "$name" $((width - 34)))" "$(human "$size")" \
          "$(downloaded_here "$name" && echo Downloaded || echo Uploaded)")" off)
        names+=("$name")
      fi
    done
    while IFS= read -r -d '' f; do left+=("$f"); leftsize=$((leftsize + $(stat -c %s "$f"))); done < <(unfinished_files)
    [ ${#left[@]} -eq 0 ] || rows+=(unfinished "$(printf "%-$((width - 34))s %9s  %-10s" "Unfinished Downloads" "$(human "$leftsize")" "Leftovers")" off)

    text="Select what to delete. '${STORAGE}': $(human "$total") of ISOs, $(human $(($(free_kib "$ISO_DIR") * 1024))) free."
    type="$(list_storages | awk -v s="$STORAGE" '$1==s{print $2}')"
    case "$type" in nfs | cifs | cephfs | glusterfs) text+=$'\n'"Shared storage: guests on hosts outside this cluster are not checked."; n=$((n + 1)) ;; esac
    if [ -n "$blocked" ]; then text+=$'\n\nIn use, cannot be deleted:\n'"$blocked"; n=$((n + 2)); fi
    if [ ${#rows[@]} -eq 0 ]; then msg "Manage ISO Images" "$([ -n "$blocked" ] && echo "$text" || echo "There are no ISO images on '${STORAGE}'.")" $((n + 9)); return 0; fi
    lines="$(tput lines 2>/dev/null)"; [[ "$lines" =~ ^[0-9]+$ ]] || lines=24
    list=$((${#rows[@]} / 3)); [ "$list" -le $((lines - 10 - n)) ] || list=$((lines - 10 - n)); [ "$list" -ge 3 ] || list=3
    pick="$(wt --title "Manage ISO Images" --notags --ok-button "Delete" --cancel-button "Back" --checklist "$text" $((list + n + 8)) "$width" "$list" "${rows[@]}")" || return 0
    pick="${pick//\"/}"; [ -n "$pick" ] || { msg "Manage ISO Images" "Nothing was selected. Use Space to select an ISO first." 8; continue; }

    chosen=""; size=0; n=0
    for i in $pick; do
      if [ "$i" = unfinished ]; then chosen+="Unfinished downloads (${#left[@]} files)"$'\n'; size=$((size + leftsize))
      else
        chosen+="${names[$i]}$(downloaded_here "${names[$i]}" || echo "  (uploaded by you)")"$'\n'
        size=$((size + $(stat -c %s "${ISO_DIR}/${names[$i]}" 2>/dev/null || echo 0)))
      fi
      n=$((n + 1))
    done
    scroll=(); [ "$n" -le $((lines - 12)) ] || { n=$((lines - 12)); scroll=(--scrolltext); }
    wt --title "Delete ISO Images" --defaultno "${scroll[@]}" --yesno "Permanently delete these from '${STORAGE}'? This frees $(human "$size").

${chosen}" $((n + 10)) "$width" || continue
    clear; LAST_ERR=""; head1 "Delete ISO Images"
    for i in $pick; do
      if [ "$i" = unfinished ]; then
        if run rm -f -- "${left[@]}"; then ok "Deleted ${#left[@]} unfinished files"; result "Deleted" "Unfinished downloads"
        else err "Could not delete every unfinished file"; result "Failed" "Unfinished downloads"; fi
      else delete_iso "${names[$i]}"; fi
    done
    show_results
  done
}

# ------------------------------------------------------------------- TUI ----

wt() { whiptail --backtitle "PVE Primer ${VERSION}  |  $(hostname)" "$@" 3>&1 1>&2 2>&3; }
msg() { wt --title "$1" --msgbox "$2" "${3:-12}" 74; }
yesno() { [ "$ASSUME_YES" = 1 ] && return 0; wt --title "$1" --yesno "$2" "${3:-12}" 74; }

show_results() {
  local text
  [ ${#RESULTS[@]} -eq 0 ] && return 0
  text="$(printf '%s\n' "${RESULTS[@]}")"; RESULTS=()
  if [ "$TUI" = 1 ]; then
    printf '\n  Press Enter to continue '; read -r _
    msg "Results" "${text}"$'\n\n'"Log: ${LOG}" 20
  else
    printf '\nResults\n%s\n' "$text"
  fi
}

choose_storage() {
  local rows=() s t free pick
  while read -r s t free; do rows+=("$s" "$(printf '%-20s %-8s %6s GiB free' "$s" "$t" "$((free / 1048576))")"); done < <(list_storages)
  [ ${#rows[@]} -gt 0 ] || { msg "ISO Storage" "No active storage accepts ISO images."; return 1; }
  pick="$(wt --title "ISO Storage" --notags --menu "Where should ISO images be kept?" 16 74 8 "${rows[@]}")" || return 1
  use_storage "$pick" && { [ "$DRY_RUN" = 1 ] || printf '%s\n' "$pick" >"${STATE_DIR}/storage"; }
}

# Shown when a token is already saved, so it is never replaced by accident
token_menu() {
  local pick state renew toggle
  [ -s "$TOKEN_FILE" ] || { set_token; return; }
  state="Expires:     $(date -d "@$(token_expiry)" +%F) if not used before then"
  token_lapsed && state="Expired:     $(date -d "@$(token_expiry)" +%F), by the 30-day rule"
  [ -f "$TOKEN_BAD" ] && state="Status:      Rejected by Red Hat, needs replacing"
  if renew_on; then renew="On, twice a week"; toggle="Turn Off Auto-Renew"; else renew="Off"; toggle="Turn On Auto-Renew"; fi
  pick="$(wt --title "Red Hat Token" --notags --cancel-button "Back" --menu \
    "A Red Hat token is already saved on this node.\n\nAdded:       $(date -r "$TOKEN_FILE" +%F)\nLast used:   $(date -d "@$(token_last_used)" +%F)\n${state}\nAuto-renew:  ${renew}" 20 66 6 \
    keep    "Keep Saved Token" \
    renew   "Renew Now" \
    toggle  "$toggle" \
    check   "Test Saved Token" \
    replace "Replace Saved Token" \
    remove  "Remove Saved Token")" || return 0
  case "$pick" in
    renew) clear; renew_token; show_results ;;
    toggle)
      if renew_on; then renew_disable; msg "Auto-Renew" "Auto-renew is off. The token expires after 30 days without use." 8
      else renew_setup; fi ;;
    check) clear; check_redhat; show_results ;;
    replace) set_token ;;
    remove)
      wt --title "Remove Red Hat Token" --defaultno --yesno \
        "Remove the saved token from this node?\n\nRHEL downloads and refreshes will need a new one. This does not revoke the token at Red Hat." 11 66 || return 0
      run rm -f "$TOKEN_FILE" "$TOKEN_USED" "$TOKEN_BAD"; RH_ACCESS=""; renew_disable
      [ "$DRY_RUN" = 1 ] || msg "Red Hat Token" "The saved token was removed." 8 ;;
  esac
}

renew_setup() {
  if renew_enable; then msg "Auto-Renew" "Auto-renew is on. This node signs in to Red Hat twice a week, which keeps the token active." 9
  else msg "Auto-Renew" "Auto-renew could not be turned on. See ${LOG}." 8; fi
}

offer_renew() {
  renew_on && return 0
  wt --title "Auto-Renew" --yesno "Red Hat expires a token after 30 days without use.\n\nKeep this one active automatically? The node will sign in to Red Hat twice a week. You can change this later under Red Hat Token." 12 66 && renew_setup
}

# Shown once when the menu opens, only when something needs doing
token_notice() {
  [ -s "$TOKEN_FILE" ] || return 0
  if [ -f "$TOKEN_BAD" ]; then
    msg "Red Hat Token" "Red Hat rejected the saved token the last time it was used.\n\nChoose Red Hat Token, then Replace Saved Token, before downloading RHEL." 11; return
  fi
  [ "$(token_days_left)" -le 7 ] || return 0
  wt --title "Red Hat Token" --yesno "The saved Red Hat token was last used on $(date -d "@$(token_last_used)" +%F) and expires 30 days after that, on $(date -d "@$(token_expiry)" +%F).\n\nTry to renew it now?" 11 66 || return 0
  clear; renew_token; show_results
}

set_token() {
  local token had=0
  [ -s "$TOKEN_FILE" ] && had=1
  token="$(wt --title "Red Hat Token" --passwordbox \
    "RHEL downloads need your Red Hat account. Create an offline token at:\n\n  https://access.redhat.com/management/api\n\nIt is saved in ${TOKEN_FILE}, readable by root only, and used for every later download and refresh. Red Hat lets it lapse after 30 days without use." 17 74)" || return 1
  token="${token//[[:space:]]/}"
  [[ "$token" =~ ^[A-Za-z0-9._-]{100,}$ ]] || { msg "Red Hat Token" "That does not look like an offline token, so it was not saved.$([ "$had" = 0 ] || printf '\n\nYour existing token is unchanged.')"; return 1; }
  [ "$DRY_RUN" = 1 ] && return 0
  # Checked before anything is written, so a bad paste cannot destroy a working token
  RH_ACCESS=""; RH_CODE=""
  clear; info "Checking the token with Red Hat (up to a minute on a slow connection)"
  if ! RHSM_OFFLINE_TOKEN="$token" rhsm_login 2>/dev/null; then
    RH_ACCESS=""
    if [ "$had" = 1 ]; then msg "Red Hat Token" "${LAST_ERR}\n\nThe new token was not saved. Your existing token is unchanged."; return 1; fi
    if [[ "$RH_CODE" == 40[01] ]]; then msg "Red Hat Token" "${LAST_ERR}\n\nThe token was not saved."; return 1; fi
    save_token "$token" || { msg "Red Hat Token" "The token could not be written to ${TOKEN_FILE}."; return 1; }
    rm -f "$TOKEN_USED" "$TOKEN_BAD"
    msg "Red Hat Token" "${LAST_ERR}\n\nThe token was saved without being checked. Later, open Red Hat Token and choose Test Saved Token."
    return 1
  fi
  save_token "$token" || { msg "Red Hat Token" "The token could not be written to ${TOKEN_FILE}."; return 1; }
  token_used
  msg "Red Hat Token" "Red Hat accepted the token, and it is $([ "$had" = 1 ] && echo "saved in place of the old one" || echo saved).\n\nTo confirm RHEL downloads will work too, open Red Hat Token and choose Test Saved Token."
  offer_renew
  return 0
}

save_token() {
  (umask 077; mkdir -p "$CONF_DIR" && printf '%s\n' "$1" >"${TOKEN_FILE}.new" && mv -f "${TOKEN_FILE}.new" "$TOKEN_FILE")
}

menu_host() {
  local pick t on rows=() text="Space selects, Enter runs. Changed files are backed up first."
  split_tasks repos update microcode nag ha_off iommu_on
  for t in "${OPEN_TASKS[@]}"; do
    case "$t" in repos | update | microcode | nag) on=on ;; *) on=off ;; esac
    rows+=("$t" "$(task_label "$t")" "$on")
  done
  [ "$BLOCKED_LINES" = 0 ] || text+=$'\n\nNot available:\n'"$BLOCKED_TEXT"
  pick="$(wt --title "Host Setup" --notags --checklist "$text" \
    $((10 + ${#OPEN_TASKS[@]} + (BLOCKED_LINES ? BLOCKED_LINES + 2 : 0))) 74 ${#OPEN_TASKS[@]} "${rows[@]}")" || return 0
  [ -n "$pick" ] || return 0
  clear
  for t in "${OPEN_TASKS[@]}"; do [[ " $pick " == *"\"$t\""* ]] && run_task "$t"; done
  show_results
  offer_reboot
}

menu_undo() {
  local pick t rows=() text="Backups of edited files are in /var/backups/${APP}."
  split_tasks ha_on iommu_off nag_restore
  [ "$BLOCKED_LINES" = 0 ] || text+=$'\n\nNot available:\n'"$BLOCKED_TEXT"
  if [ ${#OPEN_TASKS[@]} -eq 0 ]; then msg "Undo Host Changes" "There is nothing to undo."$'\n\n'"${BLOCKED_TEXT}" 13; return 0; fi
  for t in "${OPEN_TASKS[@]}"; do rows+=("$t" "$(task_label "$t")"); done
  pick="$(wt --title "Undo Host Changes" --notags --menu "$text" \
    $((10 + ${#OPEN_TASKS[@]} + (BLOCKED_LINES ? BLOCKED_LINES + 2 : 0))) 74 ${#OPEN_TASKS[@]} "${rows[@]}")" || return 0
  clear; run_task "$pick"; show_results; offer_reboot
}

offer_reboot() {
  [ "$DRY_RUN" = 0 ] && reboot_needed || return 0
  # Never implied by --yes
  wt --title "Reboot" --yesno "A new kernel, kernel option or CPU microcode is waiting for a reboot. Reboot now?" 9 74 && systemctl reboot
}

menu_isos() {
  local rows=() e id label size state pick total=0 virtio=0 blocked="" n=0 text height list entries=()
  pick_storage || { msg "ISO Images" "No usable ISO storage."; return 0; }
  forget_deleted
  for e in "${CATALOG[@]}"; do
    entries+=("$e")
    [ "${e%%|*}" = win11 ] && entries+=("win11virtio|Windows 11 Pro + VirtIO Drivers|7")
  done
  for e in "${entries[@]}"; do
    IFS='|' read -r id label size <<<"$e"
    state=""; tracked "$id" && state="Downloaded"
    if [ -n "$(iso_blocked "$id")" ]; then
      blocked+="$(printf '%-34s %s' "$label" "$(iso_blocked "$id")${state:+ ($state)}")"$'\n'; n=$((n + 1))
    else rows+=("$id" "$(printf '%-34s %3s GiB  %-10s' "$label" "$size" "$state")" off); fi
  done
  text="Saving to '${STORAGE}', $(($(free_kib "$ISO_DIR") / 1048576)) GiB free. Sizes are approximate."
  [ "$n" = 0 ] || { text+=$'\n\nNot available on this node:\n'"$blocked"; n=$((n + 2)); }
  # Fit the terminal; the list scrolls when it is too short
  height="$(tput lines 2>/dev/null)"; [[ "$height" =~ ^[0-9]+$ ]] || height=24
  list=$((${#rows[@]} / 3)); [ "$list" -le $((height - 10 - n)) ] || list=$((height - 10 - n))
  [ "$list" -ge 3 ] || list=3
  pick="$(wt --title "Download ISO Images" --notags --checklist "$text" $((list + n + 8)) 74 "$list" "${rows[@]}")" || return 0
  pick="${pick//\"/}"; [ -n "$pick" ] || return 0
  if [[ " $pick " == *" win11virtio "* ]]; then virtio=1; pick="$(tr ' ' '\n' <<<"$pick" | grep -vx win11virtio | paste -sd' ' -)"; fi
  for e in "${CATALOG[@]}"; do IFS='|' read -r id label size <<<"$e"; [[ " $pick " == *" $id "* ]] && total=$((total + size)); done
  if [[ "$pick" == *rhel* ]] && ! rhsm_token >/dev/null; then set_token || return 0; fi
  if [ $((total * 1048576)) -gt "$(free_kib "$ISO_DIR")" ]; then
    yesno "Disk Space" "The selection is about ${total} GiB, more than is free on ${STORAGE}. Images that do not fit are skipped. Continue?" || return 0
  fi
  clear
  for id in $pick; do get_iso "$id"; done
  [ "$virtio" = 1 ] && inject_virtio
  show_results
}

menu_refresh() {
  pick_storage || { msg "Refresh ISOs" "No usable ISO storage."; return 0; }
  yesno "Refresh ISOs" "Check every image this tool downloaded to ${STORAGE}, fetch newer releases, and delete the version each one replaces?\n\nThe old file goes only after the new one is verified. ISOs you uploaded yourself, and images still attached to a VM, are never deleted." 14 || return 0
  clear; refresh_isos; show_results
}

# Newest task at the top, while the steps inside each task keep the order they ran in
log_newest_first() {
  tail -2000 "$LOG" | awk '
    /^[0-9-]+ [0-9:]+ == / || NR==1 { n++ }
    { block[n] = block[n] $0 "\n" }
    END { for (i=n; i>0; i--) printf "%s%s", block[i], (i>1 ? "\n" : "") }'
}

# As large as the terminal allows, because whiptail cuts off a box that does not fit
show_log() {
  local t cols lines
  [ -s "$LOG" ] || { msg "Log" "Nothing logged yet."; return 0; }
  cols="$(tput cols 2>/dev/null)"; [[ "$cols" =~ ^[0-9]+$ ]] || cols=80
  lines="$(tput lines 2>/dev/null)"; [[ "$lines" =~ ^[0-9]+$ ]] || lines=24
  cols=$((cols - 4)); [ "$cols" -le 120 ] || cols=120
  lines=$((lines - 4)); [ "$lines" -le 40 ] || lines=40
  t="$(mktemp)" || return 0
  log_newest_first >"$t"
  wt --title "Activity Log (Newest Task First)" --scrolltext --textbox "$t" "$lines" "$cols"
  rm -f "$t"
}

main_menu() {
  local pick=host
  while true; do
    pick="$(wt --title "Main Menu" --notags --cancel-button "Exit" --default-item "$pick" --menu "" 15 60 6 \
      host   "Host Setup" \
      undo   "Undo Host Changes" \
      isos   "ISO Images" \
      token  "$(token_label)" \
      update "Update This Tool" \
      log    "View Log")" || { clear; return 0; }
    case "$pick" in
      host) menu_host ;;
      undo) menu_undo ;;
      isos) iso_menu ;;
      token) token_menu ;;
      update) menu_update ;;
      log) show_log ;;
    esac
  done
}

# Comes back here after each task, with the last choice still highlighted
iso_menu() {
  local pick=download
  while true; do
    pick="$(wt --title "ISO Images" --notags --cancel-button "Back" --default-item "$pick" --menu "" 14 60 5 \
      download "Download ISO Images" \
      refresh  "Refresh Downloaded ISOs" \
      manage   "Manage ISO Images" \
      virtio   "Build Windows 11 ISO with VirtIO Drivers" \
      storage  "Choose ISO Storage")" || return 0
    case "$pick" in
      download) menu_isos ;;
      refresh) menu_refresh ;;
      manage) menu_manage ;;
      virtio)
        if [ -n "$(iso_blocked win11)" ]; then msg "Windows 11" "Windows 11 cannot run on this node: it needs a newer CPU." 8
        else clear; inject_virtio; show_results; fi ;;
      storage) choose_storage ;;
    esac
  done
}

# ------------------------------------------------------------------- main ----

usage() {
  cat <<EOF
${APP} ${VERSION}: Proxmox VE 9 post-install and ISO library tool

  ${APP}                     open the menu
  ${APP} --all               repos, updates and notice, without questions
  ${APP} --host LIST         any of: repos,update,microcode,nag,nag_restore,ha_off,ha_on,iommu_on,iommu_off
  ${APP} --iso LIST          download images by id (see --list)
  ${APP} --inject-virtio     build the Windows 11 ISO with VirtIO drivers
  ${APP} --refresh           update downloaded images and remove replaced ones
  ${APP} --check-redhat      test the Red Hat token and RHEL access, without downloading
  ${APP} --renew-token       use the saved Red Hat token once, which restarts its 30 days
  ${APP} --check-update      see whether GitHub has a newer version of this tool
  ${APP} --update            install the newer version, if there is one
  ${APP} --list              show image ids

  --storage NAME   Proxmox storage to use for ISOs
  --any-cpu        allow images this node's CPU cannot run, for storage shared with a newer node
  --dry-run        show what would change, change nothing
  RHSM_OFFLINE_TOKEN=...   Red Hat token from the environment instead of the saved one
EOF
}

# This tool was called pve-lab-setup up to version 1.7.0. The first run under the new name moves
# everything over: settings, Red Hat token, ISO records, backups, log, auto-renew and the notice patch.
migrate_old_name() {
  local old=pve-lab-setup f renew=0
  [ -d "/var/lib/$old" ] || [ -d "/root/.config/$old" ] || [ -f "/usr/local/sbin/$old" ] || return 0
  if [ "$DRY_RUN" = 1 ]; then echo "    [dry run] move the settings of $old to ${APP}"; return 0; fi
  exec 8>"/run/lock/$old.lock"
  flock -n 8 || die "The old $old is still open. Close it first, then run ${APP} again"
  info "Moving your settings from $old to ${APP}"

  move_dir "/var/lib/$old" "$STATE_DIR" && move_dir "/root/.config/$old" "$CONF_DIR" \
    && move_dir "/var/backups/$old" "/var/backups/${APP}" || die "Could not move the old settings. Nothing was deleted"
  # The copy kept for Go Back has the old name inside, and the update source is no longer a setting
  rm -f "$PREVIOUS"
  rm -f "${CONF_DIR}/update-repo"
  if [ -f "/var/log/$old.log" ]; then
    { cat "/var/log/$old.log"; cat "$LOG" 2>/dev/null; } >"${LOG}.new" && mv -f "${LOG}.new" "$LOG" && rm -f "/var/log/$old.log"
  fi
  for f in reboot microcode; do [ ! -e "/run/$old.$f" ] || mv -f "/run/$old.$f" "/run/${APP}.$f"; done
  if [ -f "/etc/modules-load.d/$old-vfio.conf" ]; then mv -f "/etc/modules-load.d/$old-vfio.conf" "/etc/modules-load.d/${APP}-vfio.conf"; fi

  if [ -f "/usr/local/sbin/$old-nag" ] || [ -f "/etc/apt/apt.conf.d/99-$old-nag" ]; then
    for f in /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.min.js; do
      [ ! -f "$f" ] || sed -i "s/$old-nag/${APP}-nag/g" "$f"
    done
    install_nag_files && rm -f "/etc/apt/apt.conf.d/99-$old-nag" "/usr/local/sbin/$old-nag"
  fi

  f="/etc/systemd/system/$old-token-renew"
  if [ -f "$f.timer" ]; then
    timeout -k 2 5 systemctl is-enabled --quiet "$old-token-renew.timer" 2>/dev/null && renew=1
    systemctl disable --now "$old-token-renew.timer" >/dev/null 2>&1
    rm -f "$f.timer" "$f.service"
    if [ "$renew" = 1 ]; then renew_enable || warn "Auto-renew could not be moved. Turn it on again under Red Hat Token"
    else systemctl daemon-reload >/dev/null 2>&1; fi
  fi
  rm -f "/usr/local/sbin/$old" "/run/lock/$old.lock"
  exec 8>&-
  ok "Done. From now on the command is ${APP}"
}

move_dir() { # <old> <new>; merges without overwriting when the new one already exists
  [ -d "$1" ] || return 0
  if [ ! -e "$2" ]; then mkdir -p "$(dirname "$2")" && mv "$1" "$2"; return; fi
  cp -a --update=none "$1/." "$2/" && rm -rf --one-file-system "$1"
}

install_self() {
  [ "$DRY_RUN" = 0 ] || return 0
  local src="${BASH_SOURCE[0]:-}"
  if [ -n "${BASH_EXECUTION_STRING:-}" ]; then
    printf '%s\n' "$BASH_EXECUTION_STRING" | write_file "$INSTALL_PATH" 755
  elif [ -f "$src" ] && [ "$(readlink -f "$src")" != "$INSTALL_PATH" ]; then
    write_file "$INSTALL_PATH" 755 <"$src"
  fi
}

main() {
  local host="" isos="" inject=0 refresh=0 check=0 renew=0 selfup="" id t major
  TUI=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --all) host="repos,update,nag"; TUI=0 ;;
      --host) host="${2:-}"; TUI=0; shift ;;
      --iso) isos="${2:-}"; TUI=0; shift ;;
      --inject-virtio) inject=1; TUI=0 ;;
      --refresh) refresh=1; TUI=0 ;;
      --check-redhat) check=1; TUI=0 ;;
      --renew-token) renew=1; TUI=0 ;;
      --check-update) selfup=check; TUI=0 ;;
      --update) selfup=install; TUI=0 ;;
      --storage) STORAGE="${2:-}"; shift ;;
      --any-cpu) ANY_CPU=1 ;;
      --dry-run) DRY_RUN=1 ;;
      --list) for t in "${CATALOG[@]}"; do IFS='|' read -r id major _ <<<"$t"; printf '%-12s %s\n' "$id" "$major"; done; return 0 ;;
      -h | --help) usage; return 0 ;;
      *) usage >&2; return 2 ;;
    esac
    shift || { usage >&2; return 2; }
  done
  [ "$TUI" = 1 ] || ASSUME_YES=1

  for t in ${host//,/ }; do
    case "$t" in repos | update | microcode | nag | nag_restore | ha_off | ha_on | iommu_on | iommu_off) ;; *) echo "Unknown host task: $t" >&2; return 2 ;; esac
  done
  for t in ${isos//,/ }; do valid_id "$t" || { echo "Unknown image id: $t (see --list)" >&2; return 2; }; done
  for t in ${isos//,/ }; do
    [ -z "$(iso_blocked "$t")" ] || { echo "$(label_of "$t") cannot run on this node's CPU. Add --any-cpu to download it anyway" >&2; return 2; }
  done

  [ "$(id -u)" = 0 ] || die "Run this as root"
  command -v pveversion >/dev/null || die "This is not a Proxmox VE node"
  major="$(pveversion | sed -nE 's|^pve-manager/([0-9]+)\..*|\1|p')"
  [ "$major" = 9 ] || die "Only Proxmox VE 9 is supported (found: $(pveversion))"

  # Renewing only signs in, so the timer is not blocked by an open menu
  if [ "$renew" = 1 ]; then renew_token; show_results; return "$FAILED"; fi

  exec 9>/run/lock/${APP}.lock
  flock -n 9 || die "Another ${APP} is already running"
  migrate_old_name
  if [ "$DRY_RUN" = 0 ]; then
    mkdir -p "$STATE_DIR" && touch "$LOG" && chmod 640 "$LOG"
    install_self
  fi

  if [ "$TUI" = 1 ]; then
    [ -t 0 ] || die "The menu needs a terminal. See --help for non-interactive use"
    token_notice; main_menu; return 0
  fi
  if [ -n "$selfup" ]; then task_self_update "$selfup"; show_results; return "$FAILED"; fi
  for t in ${host//,/ }; do run_task "$t"; done
  [ "$check" = 1 ] && check_redhat
  if [ -n "$isos" ]; then
    pick_storage || return 1
    for id in ${isos//,/ }; do get_iso "$id"; done
  fi
  [ "$inject" = 1 ] && inject_virtio
  [ "$refresh" = 1 ] && refresh_isos
  show_results
  [ -n "$host" ] && [ "$DRY_RUN" = 0 ] && reboot_needed && warn "A reboot is needed to finish"
  return "$FAILED"
}

main "$@"
