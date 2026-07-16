#!/usr/bin/env bash
#===============================================================================
#
#  Roman Server Migrator  v1.1.0
#  Production-grade Ubuntu → Ubuntu server migration utility
#
#  Targets  : Ubuntu 20.04 / 22.04 / 24.04
#  Language : Pure Bash (no Python / Ansible / Docker dependency to *run*)
#  Tools    : rsync, ssh, tar, systemctl, iptables/nft, mysqldump, pg_dumpall
#
#  Design
#  ------
#  * set -Eeuo pipefail + ERR/INT/TERM/EXIT traps
#  * rsync -aAXH --numeric-ids --partial --inplace --delete-delay
#  * Destination public IP / gateway / iface / hostname / machine-id preserved
#  * Rollback via full copy (never hardlinks — incompatible with --inplace)
#  * Resume via phase state file + rsync --partial
#  * MIGRATION_ACTIVE flag prevents recursive ERR→rollback storms
#
#===============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

#-------------------------------------------------------------------------------
# CONSTANTS
#-------------------------------------------------------------------------------
readonly SCRIPT_NAME="Roman Server Migrator"
readonly SCRIPT_VERSION="1.1.0"

readonly LOG_DIR="/var/log/roman-migrator"
readonly STATE_DIR="/var/lib/roman-migrator"
readonly WORK_DIR="/var/tmp/roman-migrator"
readonly BACKUP_DIR="${STATE_DIR}/backups"
readonly SNAPSHOT_DIR="${STATE_DIR}/snapshots"
EXPORT_DIR="${WORK_DIR}/exports"
readonly STATE_FILE="${STATE_DIR}/migration.state"
readonly LOCK_FILE="${STATE_DIR}/migrator.lock"

readonly RSYNC_BASE_OPTS=(
  -aAXH
  --numeric-ids
  --delete-delay
  --partial
  --inplace
  --info=progress2
  --human-readable
  --timeout=300
)

# Hardware / identity / destination-network paths never overwritten from source
readonly EXCLUDE_ALWAYS=(
  "/dev/*"
  "/proc/*"
  "/sys/*"
  "/run/*"
  "/tmp/*"
  "/var/tmp/*"
  "/lost+found"
  "/boot/efi/*"
  "/boot/grub/*"
  "/boot/grub2/*"
  "/lib/modules/*"
  "/lib/firmware/*"
  "/usr/lib/modules/*"
  "/var/lib/roman-migrator/*"
  "/var/log/roman-migrator/*"
  "/var/tmp/roman-migrator/*"
  "/etc/fstab"
  "/etc/crypttab"
  "/etc/mtab"
  "/etc/machine-id"
  "/var/lib/dbus/machine-id"
  "/etc/hostname"
  "/etc/hosts"
  "/etc/netplan/*"
  "/etc/network/interfaces"
  "/etc/network/interfaces.d/*"
  "/etc/systemd/network/*"
  "/etc/NetworkManager/system-connections/*"
  "/etc/udev/rules.d/*-net*.rules"
  "/etc/udev/rules.d/*persistent-net*"
)

# Live DB datadirs — migrated via dump/restore, not raw rsync
readonly EXCLUDE_DB_LIVE=(
  "/var/lib/mysql/*"
  "/var/lib/mariadb/*"
  "/var/lib/postgresql/*"
  "/var/lib/pgsql/*"
)

#-------------------------------------------------------------------------------
# MUTABLE GLOBALS
#-------------------------------------------------------------------------------
VERBOSE=0
DEBUG=0
DRY_RUN=0
PARALLEL_JOBS=2

SRC_HOST=""
SRC_USER="root"
SRC_PORT="22"
DST_HOST="localhost"
DST_USER="root"
DST_PORT="22"
SSH_KEY=""
SSH_OPTS=()

LOG_FILE="/dev/null"
MIGRATION_ACTIVE=0
_CLEANUP_DONE=0
_IN_ROLLBACK=0
COMMAND="menu"
RESTORE_PATH=""

# Detection inventory (always initialised for set -u)
PG_FOUND=0
PGN_FOUND=0
DB_SQLITE=0
DB_MYSQL=0
DB_MARIADB=0
DB_POSTGRES=0
SSL_LETSENCRYPT=0
SSL_CERTBOT=0
SSL_ACME=0
VPN_WIREGUARD=0
VPN_OPENVPN=0
VPN_GRE=0
HAS_IPTABLES=0
HAS_NFT=0
HAS_BBR=0
DOCKER_FOUND=0
PG_PATHS=()
PG_SERVICES=()
PGN_PATHS=()
PGN_SERVICES=()

#-------------------------------------------------------------------------------
# COLOURS
#-------------------------------------------------------------------------------
if [[ -t 1 ]] && command -v tput >/dev/null 2>&1; then
  C_RESET="$(tput sgr0)"; C_BOLD="$(tput bold)"; C_DIM="$(tput dim)"
  C_RED="$(tput setaf 1)"; C_GREEN="$(tput setaf 2)"; C_YELLOW="$(tput setaf 3)"
  C_CYAN="$(tput setaf 6)"
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_CYAN=""
fi

#-------------------------------------------------------------------------------
# LOGGING
#-------------------------------------------------------------------------------

###############################################################################
# log_init — create log/state dirs and open daily log (requires root)
###############################################################################
log_init() {
  mkdir -p "${LOG_DIR}" "${STATE_DIR}" "${WORK_DIR}" "${BACKUP_DIR}" \
           "${SNAPSHOT_DIR}" "${EXPORT_DIR}"
  chmod 750 "${LOG_DIR}" "${STATE_DIR}" 2>/dev/null || true
  LOG_FILE="${LOG_DIR}/migrator-$(date +%Y%m%d).log"
  touch "${LOG_FILE}"
  chmod 640 "${LOG_FILE}" 2>/dev/null || true
}

###############################################################################
# _log LEVEL MESSAGE — timestamped logger
###############################################################################
_log() {
  local level="$1"; shift
  local msg="$*"
  local ts line
  ts="$(date '+%Y-%m-%d %H:%M:%S')"
  line="[${ts}] [${level}] ${msg}"
  printf '%s\n' "${line}" >>"${LOG_FILE}" 2>/dev/null || true

  case "${level}" in
    ERROR)   printf '%s%s[ERROR]%s %s\n' "${C_RED}"    "${C_BOLD}" "${C_RESET}" "${msg}" >&2 ;;
    WARN)    printf '%s%s[WARN]%s  %s\n' "${C_YELLOW}" "${C_BOLD}" "${C_RESET}" "${msg}" >&2 ;;
    SUCCESS) printf '%s%s[OK]%s    %s\n' "${C_GREEN}"  "${C_BOLD}" "${C_RESET}" "${msg}" ;;
    INFO)    printf '%s[INFO]%s  %s\n'   "${C_CYAN}"   "${C_RESET}" "${msg}" ;;
    DEBUG)
      if [[ "${DEBUG}" -eq 1 ]]; then
        printf '%s[DEBUG]%s %s\n' "${C_DIM}" "${C_RESET}" "${msg}"
      fi
      ;;
    VERBOSE)
      if [[ "${VERBOSE}" -eq 1 || "${DEBUG}" -eq 1 ]]; then
        printf '%s[VERB]%s  %s\n' "${C_DIM}" "${C_RESET}" "${msg}"
      fi
      ;;
    *)       printf '%s\n' "${msg}" ;;
  esac
  return 0
}

log_info()    { _log INFO    "$@"; }
log_warn()    { _log WARN    "$@"; }
log_error()   { _log ERROR   "$@"; }
log_success() { _log SUCCESS "$@"; }
log_debug()   { _log DEBUG   "$@"; }
log_verbose() { _log VERBOSE "$@"; }

###############################################################################
# die — fatal error (does not trigger ERR rollback; EXIT still cleans lock)
###############################################################################
die() {
  MIGRATION_ACTIVE=0
  log_error "$@"
  exit 1
}

#-------------------------------------------------------------------------------
# TRAPS
#-------------------------------------------------------------------------------

###############################################################################
# cleanup — release lock owned by this PID
###############################################################################
cleanup() {
  [[ "${_CLEANUP_DONE}" -eq 1 ]] && return 0
  _CLEANUP_DONE=1
  if [[ -f "${LOCK_FILE}" ]]; then
    local lock_pid
    lock_pid="$(cat "${LOCK_FILE}" 2>/dev/null || true)"
    if [[ "${lock_pid}" == "$$" ]]; then
      rm -f "${LOCK_FILE}"
    fi
  fi
  log_debug "Cleanup complete (pid $$)" || true
  return 0
}

###############################################################################
# on_error — ERR trap; rollback only when a migration was actively destructive
###############################################################################
on_error() {
  local exit_code=$?
  local line_no="${1:-unknown}"

  # Avoid recursion if we are already rolling back or exiting intentionally
  if [[ "${_IN_ROLLBACK}" -eq 1 ]]; then
    log_error "Error during rollback at line ${line_no} (exit=${exit_code})"
    cleanup
    exit "${exit_code}"
  fi

  log_error "Command failed (exit=${exit_code}) at line ${line_no}"
  log_error "See log: ${LOG_FILE}"

  if [[ "${MIGRATION_ACTIVE}" -eq 1 && -f "${STATE_DIR}/.rollback_pending" ]]; then
    log_warn "Migration failure — initiating automatic rollback"
    _IN_ROLLBACK=1
    MIGRATION_ACTIVE=0
    set +e
    rollback_restore
    set -e
    _IN_ROLLBACK=0
  fi

  MIGRATION_ACTIVE=0
  cleanup
  exit "${exit_code}"
}

trap 'on_error ${LINENO}' ERR
trap cleanup EXIT
trap 'log_warn "Interrupted"; MIGRATION_ACTIVE=0; cleanup; exit 130' INT TERM

###############################################################################
# acquire_lock — single-instance guard
###############################################################################
acquire_lock() {
  mkdir -p "${STATE_DIR}"
  if [[ -f "${LOCK_FILE}" ]]; then
    local old_pid
    old_pid="$(cat "${LOCK_FILE}" 2>/dev/null || echo "")"
    if [[ -n "${old_pid}" ]] && kill -0 "${old_pid}" 2>/dev/null; then
      die "Another migrator instance is running (pid ${old_pid})"
    fi
    log_warn "Stale lock (pid ${old_pid}) — removing"
    rm -f "${LOCK_FILE}"
  fi
  echo "$$" >"${LOCK_FILE}"
}

#-------------------------------------------------------------------------------
# STATE (RESUME) — values stored base64 to allow = , newlines safely
#-------------------------------------------------------------------------------

###############################################################################
# state_set KEY VALUE
###############################################################################
state_set() {
  local key="$1" value="$2"
  local enc
  mkdir -p "${STATE_DIR}"
  touch "${STATE_FILE}"
  enc="$(printf '%s' "${value}" | base64 -w0 2>/dev/null || printf '%s' "${value}" | base64)"
  if grep -q "^${key}=" "${STATE_FILE}" 2>/dev/null; then
    local tmp
    tmp="$(mktemp)"
    awk -F= -v k="${key}" -v v="${enc}" 'BEGIN{OFS="="} $1==k{print k,v; next} {print}' \
      "${STATE_FILE}" >"${tmp}"
    mv "${tmp}" "${STATE_FILE}"
  else
    printf '%s=%s\n' "${key}" "${enc}" >>"${STATE_FILE}"
  fi
  log_debug "state_set ${key}"
}

###############################################################################
# state_get KEY [default]
###############################################################################
state_get() {
  local key="$1" default="${2:-}" enc
  if [[ -f "${STATE_FILE}" ]] && grep -q "^${key}=" "${STATE_FILE}" 2>/dev/null; then
    enc="$(grep "^${key}=" "${STATE_FILE}" | tail -n1 | cut -d= -f2-)"
    printf '%s' "${enc}" | base64 -d 2>/dev/null || printf '%s' "${default}"
  else
    printf '%s' "${default}"
  fi
}

###############################################################################
# state_clear
###############################################################################
state_clear() {
  rm -f "${STATE_FILE}" "${STATE_DIR}/.rollback_pending"
  log_info "Migration state cleared"
}

###############################################################################
# phase_done / phase_is_done
###############################################################################
phase_done() {
  local phase="$1"
  state_set "phase_${phase}" "done"
  state_set "last_phase" "${phase}"
  state_set "last_update" "$(date -Iseconds 2>/dev/null || date)"
  log_success "Phase complete: ${phase}"
}

phase_is_done() {
  local phase="$1"
  [[ "$(state_get "phase_${phase}")" == "done" ]]
}

###############################################################################
# array_join / array_split — persist string arrays via RS (\x1e)
###############################################################################
array_join() {
  local -n _aj_arr=$1
  local i s=""
  for i in "${_aj_arr[@]+"${_aj_arr[@]}"}"; do
    [[ -z "${i}" ]] && continue
    if [[ -z "${s}" ]]; then
      s="${i}"
    else
      s="${s}"$'\x1e'"${i}"
    fi
  done
  printf '%s' "${s}"
}

array_split_to() {
  local -n _as_arr=$1
  local raw="$2"
  _as_arr=()
  [[ -z "${raw}" ]] && return 0
  local IFS=$'\x1e'
  # shellcheck disable=SC2206
  _as_arr=(${raw})
}

#-------------------------------------------------------------------------------
# SSH / REMOTE
#-------------------------------------------------------------------------------

###############################################################################
# ssh_build_opts
###############################################################################
ssh_build_opts() {
  SSH_OPTS=(
    -o "StrictHostKeyChecking=accept-new"
    -o "ServerAliveInterval=30"
    -o "ServerAliveCountMax=6"
    -o "ConnectTimeout=20"
    -o "BatchMode=yes"
    -p "${SRC_PORT}"
  )
  if [[ -n "${SSH_KEY}" ]]; then
    SSH_OPTS+=(-i "${SSH_KEY}")
  fi
}

remote_host_spec() {
  printf '%s@%s' "${SRC_USER}" "${SRC_HOST}"
}

###############################################################################
# is_local_source — true when source is this host
###############################################################################
is_local_source() {
  [[ -z "${SRC_HOST}" || "${SRC_HOST}" == "localhost" || "${SRC_HOST}" == "127.0.0.1" ]]
}

###############################################################################
# rsh_cmd — single string for rsync -e (properly shell-quoted)
###############################################################################
rsh_cmd() {
  local -a parts=(ssh)
  local o
  for o in "${SSH_OPTS[@]}"; do
    parts+=("${o}")
  done
  # Produce: ssh -o ... -p 22  (each token %q-quoted)
  printf '%q ' "${parts[@]}"
}

###############################################################################
# remote_run CMD_STRING — run on source (local bash -c or ssh)
# Always pass a single command string. Soft failures: caller uses || true.
###############################################################################
remote_run() {
  local cmd="$1"
  if is_local_source; then
    log_verbose "LOCAL: ${cmd}"
    bash -c "${cmd}"
  else
    log_verbose "REMOTE $(remote_host_spec): ${cmd}"
    # shellcheck disable=SC2029
    ssh "${SSH_OPTS[@]}" "$(remote_host_spec)" "${cmd}"
  fi
}

###############################################################################
# remote_path_exists PATH — soft check (never aborts under set -e)
###############################################################################
remote_path_exists() {
  local path="$1"
  remote_run "test -e $(printf '%q' "${path}")" >/dev/null 2>&1
}

###############################################################################
# remote_cmd_exists CMD
###############################################################################
remote_cmd_exists() {
  local cmd="$1"
  remote_run "command -v $(printf '%q' "${cmd}") >/dev/null 2>&1" >/dev/null 2>&1
}

###############################################################################
# remote_find_paths GLOB_OR_PATH — expand globs ON THE SOURCE host
# Prints one absolute path per line.
###############################################################################
remote_find_paths() {
  local pattern="$1"
  # Use bash on remote so globs expand there; nullglob avoids literal leftovers
  remote_run "bash -c $(printf '%q' "shopt -s nullglob; for p in ${pattern}; do [[ -e \"\$p\" ]] && printf '%s\n' \"\$p\"; done")" \
    2>/dev/null || true
}

###############################################################################
# require_root / check_ubuntu / check_dependencies
###############################################################################
require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    printf '%s[ERROR]%s Roman Server Migrator must be run as root\n' "${C_RED}" "${C_RESET}" >&2
    exit 1
  fi
}

check_ubuntu() {
  local release="" name=""
  if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    release="${VERSION_ID:-}"
    name="${NAME:-}"
  fi
  case "${release}" in
    20.04|22.04|24.04) log_info "Detected Ubuntu ${release}" ;;
    *) log_warn "Unsupported/unknown OS (${name} ${release}). Continuing with caution." ;;
  esac
}

check_dependencies() {
  local missing=() t
  local tools=(rsync ssh tar gzip awk sed grep find systemctl base64)
  for t in "${tools[@]}"; do
    command -v "${t}" >/dev/null 2>&1 || missing+=("${t}")
  done
  if ((${#missing[@]})); then
    die "Missing required tools: ${missing[*]}"
  fi
  log_success "Dependency check passed"
}

###############################################################################
# prompt_connection / load_connection_from_state / test_ssh
###############################################################################
prompt_connection() {
  echo
  printf '%s%s── Connection Parameters ──%s\n' "${C_BOLD}" "${C_CYAN}" "${C_RESET}"
  read -r -p "Source host IP/hostname [local]: " SRC_HOST
  SRC_HOST="${SRC_HOST:-localhost}"
  if ! is_local_source; then
    read -r -p "Source SSH user [root]: " SRC_USER
    SRC_USER="${SRC_USER:-root}"
    read -r -p "Source SSH port [22]: " SRC_PORT
    SRC_PORT="${SRC_PORT:-22}"
    read -r -p "SSH private key path (optional): " SSH_KEY
  fi
  read -r -p "Destination host [localhost]: " DST_HOST
  DST_HOST="${DST_HOST:-localhost}"
  if [[ "${DST_HOST}" != "localhost" && "${DST_HOST}" != "127.0.0.1" ]]; then
    read -r -p "Destination SSH user [root]: " DST_USER
    DST_USER="${DST_USER:-root}"
    read -r -p "Destination SSH port [22]: " DST_PORT
    DST_PORT="${DST_PORT:-22}"
  fi
  ssh_build_opts
  state_set "SRC_HOST" "${SRC_HOST}"
  state_set "SRC_USER" "${SRC_USER}"
  state_set "SRC_PORT" "${SRC_PORT}"
  state_set "DST_HOST" "${DST_HOST}"
  state_set "DST_USER" "${DST_USER}"
  state_set "DST_PORT" "${DST_PORT}"
  state_set "SSH_KEY"  "${SSH_KEY}"

  if is_local_source && [[ "${DST_HOST}" == "localhost" || "${DST_HOST}" == "127.0.0.1" || -z "${DST_HOST}" ]]; then
    log_warn "Source and destination are both local — full migration will sync this host onto itself."
    read -r -p "Continue anyway? [y/N]: " yn
    [[ "${yn}" =~ ^[Yy]$ ]] || die "Aborted by operator"
  fi
}

load_connection_from_state() {
  SRC_HOST="$(state_get SRC_HOST localhost)"
  SRC_USER="$(state_get SRC_USER root)"
  SRC_PORT="$(state_get SRC_PORT 22)"
  DST_HOST="$(state_get DST_HOST localhost)"
  DST_USER="$(state_get DST_USER root)"
  DST_PORT="$(state_get DST_PORT 22)"
  SSH_KEY="$(state_get SSH_KEY)"
  ssh_build_opts
}

test_ssh() {
  if is_local_source; then
    log_success "Source is local — SSH not required"
    return 0
  fi
  log_info "Testing SSH to $(remote_host_spec):${SRC_PORT} ..."
  if ssh "${SSH_OPTS[@]}" "$(remote_host_spec)" "echo ok" >/dev/null 2>&1; then
    log_success "SSH connectivity OK"
  else
    die "Cannot SSH to $(remote_host_spec). Check key, port, and BatchMode (key-based) access."
  fi
}

#-------------------------------------------------------------------------------
# RSYNC
#-------------------------------------------------------------------------------

###############################################################################
# rsync_exclude_args — emit --exclude= lines
###############################################################################
rsync_exclude_args() {
  local e
  for e in "${EXCLUDE_ALWAYS[@]}" "${EXCLUDE_DB_LIVE[@]}"; do
    printf -- '--exclude=%s\n' "${e}"
  done
}

###############################################################################
# rsync_transfer SRC DST [extra opts...]
# SRC/DST are absolute paths. Directories should be passed with trailing /.
# Creates the destination *parent* for files, or the directory itself for dirs.
###############################################################################
rsync_transfer() {
  local src="$1" dst="$2"
  shift 2
  local -a extra=()
  # Compatible with set -u when no extra args
  if [[ $# -gt 0 ]]; then
    extra=("$@")
  fi

  local -a excludes=()
  local line
  while IFS= read -r line; do
    [[ -n "${line}" ]] && excludes+=("${line}")
  done < <(rsync_exclude_args)

  local -a opts=("${RSYNC_BASE_OPTS[@]}" "${excludes[@]}")
  if ((${#extra[@]})); then
    opts+=("${extra[@]}")
  fi
  [[ "${DRY_RUN}" -eq 1 ]] && opts+=(--dry-run)

  # Destination directory creation
  if [[ "${dst}" == */ ]]; then
    mkdir -p "${dst}"
  else
    mkdir -p "$(dirname "${dst}")"
  fi

  if is_local_source; then
    log_info "rsync local: ${src} → ${dst}"
    rsync "${opts[@]}" "${src}" "${dst}"
  else
    local rsh
    rsh="$(rsh_cmd)"
    log_info "rsync remote: $(remote_host_spec):${src} → ${dst}"
    # shellcheck disable=SC2086
    rsync "${opts[@]}" -e "${rsh% }" "$(remote_host_spec):${src}" "${dst}"
  fi
}

###############################################################################
# rsync_paths — sync each absolute path (file or directory)
###############################################################################
rsync_paths() {
  local p
  for p in "$@"; do
    if remote_path_exists "${p}"; then
      log_info "Syncing ${p}"
      if remote_run "test -d $(printf '%q' "${p}")" >/dev/null 2>&1; then
        rsync_transfer "${p%/}/" "${p%/}/"
      else
        rsync_transfer "${p}" "$(dirname "${p}")/"
      fi
    else
      log_verbose "Skip missing: ${p}"
    fi
  done
}

#-------------------------------------------------------------------------------
# NETWORK PRESERVATION
#-------------------------------------------------------------------------------

###############################################################################
# network_snapshot_dest — capture destination IP identity before overwrite
###############################################################################
network_snapshot_dest() {
  local snap="${SNAPSHOT_DIR}/dest-network"
  mkdir -p "${snap}"
  log_info "Capturing destination network configuration"

  ip -o addr show  >"${snap}/ip-addr.txt"  2>/dev/null || true
  ip -o route show >"${snap}/ip-route.txt" 2>/dev/null || true
  ip -o rule show  >"${snap}/ip-rule.txt"  2>/dev/null || true
  ip link show     >"${snap}/ip-link.txt"  2>/dev/null || true

  local def_iface def_gw def_ip=""
  def_iface="$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}' || true)"
  def_gw="$(ip route show default 2>/dev/null | awk '/default/ {print $3; exit}' || true)"
  if [[ -n "${def_iface}" ]]; then
    def_ip="$(ip -4 -o addr show dev "${def_iface}" 2>/dev/null | awk '{print $4; exit}' || true)"
  fi

  cat >"${snap}/primary.env" <<EOF
DEST_IFACE=${def_iface}
DEST_GATEWAY=${def_gw}
DEST_CIDR=${def_ip}
DEST_HOSTNAME=$(hostname -f 2>/dev/null || hostname)
EOF

  [[ -d /etc/netplan ]] && { rm -rf "${snap}/netplan"; cp -a /etc/netplan "${snap}/netplan"; } || true
  [[ -f /etc/network/interfaces ]] && cp -a /etc/network/interfaces "${snap}/" || true
  [[ -d /etc/network/interfaces.d ]] && { rm -rf "${snap}/interfaces.d"; cp -a /etc/network/interfaces.d "${snap}/interfaces.d"; } || true
  [[ -d /etc/systemd/network ]] && { rm -rf "${snap}/systemd-network"; cp -a /etc/systemd/network "${snap}/systemd-network"; } || true
  [[ -f /etc/hostname ]] && cp -a /etc/hostname "${snap}/" || true
  [[ -f /etc/hosts ]] && cp -a /etc/hosts "${snap}/" || true
  [[ -f /etc/machine-id ]] && cp -a /etc/machine-id "${snap}/" || true

  log_success "Destination network saved (iface=${def_iface} ip=${def_ip} gw=${def_gw})"
}

###############################################################################
# network_restore_dest — re-apply destination public IP / identity
###############################################################################
network_restore_dest() {
  local snap="${SNAPSHOT_DIR}/dest-network"
  [[ -d "${snap}" ]] || { log_warn "No destination network snapshot"; return 0; }

  log_info "Restoring destination network / identity"
  if [[ -d "${snap}/netplan" ]]; then
    rm -rf /etc/netplan
    cp -a "${snap}/netplan" /etc/netplan
  fi
  [[ -f "${snap}/interfaces" ]] && cp -a "${snap}/interfaces" /etc/network/interfaces
  if [[ -d "${snap}/interfaces.d" ]]; then
    mkdir -p /etc/network/interfaces.d
    cp -a "${snap}/interfaces.d/." /etc/network/interfaces.d/
  fi
  if [[ -d "${snap}/systemd-network" ]]; then
    mkdir -p /etc/systemd/network
    cp -a "${snap}/systemd-network/." /etc/systemd/network/
  fi
  [[ -f "${snap}/hostname" ]] && cp -a "${snap}/hostname" /etc/hostname
  [[ -f "${snap}/hosts" ]] && cp -a "${snap}/hosts" /etc/hosts
  [[ -f "${snap}/machine-id" ]] && cp -a "${snap}/machine-id" /etc/machine-id

  if command -v netplan >/dev/null 2>&1; then
    netplan generate 2>/dev/null || true
    netplan apply 2>/dev/null || log_warn "netplan apply failed — reboot may be required"
  fi
  log_success "Destination network restored"
}

#-------------------------------------------------------------------------------
# ROLLBACK (full copy — NEVER hardlinks with --inplace rsync)
#-------------------------------------------------------------------------------

###############################################################################
# rollback_create — snapshot critical trees via rsync copy
###############################################################################
rollback_create() {
  local stamp snap
  stamp="$(date +%Y%m%d-%H%M%S)"
  snap="${SNAPSHOT_DIR}/pre-migration-${stamp}"
  mkdir -p "${snap}"
  log_info "Creating rollback snapshot (full copy) → ${snap}"

  local paths=(/etc /opt /usr/local /root /home /srv /var/spool/cron)
  local p dest
  for p in "${paths[@]}"; do
    [[ -e "${p}" ]] || continue
    dest="${snap}${p}"
    mkdir -p "$(dirname "${dest}")"
    # Full copy only — hardlinks (cp -al) share inodes and are destroyed by --inplace
    if [[ -d "${p}" ]]; then
      mkdir -p "${dest}"
      rsync -aAXH --numeric-ids "${p}/" "${dest}/" 2>/dev/null || cp -a "${p}" "${dest}" || true
    else
      cp -a "${p}" "${dest}" 2>/dev/null || true
    fi
  done

  dpkg --get-selections >"${snap}/dpkg-selections.txt" 2>/dev/null || true
  systemctl list-unit-files --state=enabled --no-pager >"${snap}/enabled-units.txt" 2>/dev/null || true

  printf '%s\n' "${snap}" >"${STATE_DIR}/.rollback_pending"
  state_set "rollback_snap" "${snap}"
  log_success "Rollback snapshot created"
}

###############################################################################
# rollback_restore
###############################################################################
rollback_restore() {
  local snap
  snap="$(state_get rollback_snap)"
  if [[ -z "${snap}" || ! -d "${snap}" ]]; then
    [[ -f "${STATE_DIR}/.rollback_pending" ]] && snap="$(cat "${STATE_DIR}/.rollback_pending")"
  fi
  [[ -d "${snap}" ]] || { log_error "No rollback snapshot available"; return 1; }

  log_warn "Restoring rollback snapshot from ${snap}"

  [[ -d "${snap}/etc" ]] && rsync -aAXH --numeric-ids "${snap}/etc/" /etc/ || true
  [[ -d "${snap}/opt" ]] && rsync -aAXH --numeric-ids "${snap}/opt/" /opt/ || true
  [[ -d "${snap}/root" ]] && rsync -aAXH --numeric-ids "${snap}/root/" /root/ || true
  [[ -d "${snap}/home" ]] && rsync -aAXH --numeric-ids "${snap}/home/" /home/ || true
  [[ -d "${snap}/srv" ]] && rsync -aAXH --numeric-ids "${snap}/srv/" /srv/ || true
  [[ -d "${snap}/usr/local" ]] && rsync -aAXH --numeric-ids "${snap}/usr/local/" /usr/local/ || true
  [[ -d "${snap}/var/spool/cron" ]] && rsync -aAXH --numeric-ids "${snap}/var/spool/cron/" /var/spool/cron/ || true

  network_restore_dest
  systemctl daemon-reload 2>/dev/null || true
  rm -f "${STATE_DIR}/.rollback_pending"
  log_success "Rollback restore completed"
}

#-------------------------------------------------------------------------------
# DETECTION
#-------------------------------------------------------------------------------

###############################################################################
# detect_pasarguard
###############################################################################
detect_pasarguard() {
  PG_FOUND=0
  PG_PATHS=()
  PG_SERVICES=()

  local candidates=(
    /opt/pasarguard /opt/Pasarguard /opt/pasarguard-panel
    /usr/local/pasarguard /var/lib/pasarguard /etc/pasarguard /root/pasarguard
  )
  local c match
  for c in "${candidates[@]}"; do
    if remote_path_exists "${c}"; then
      PG_FOUND=1
      PG_PATHS+=("${c}")
    fi
  done
  # Glob on REMOTE
  while IFS= read -r match; do
    [[ -z "${match}" ]] && continue
    PG_FOUND=1
    PG_PATHS+=("${match}")
  done < <(remote_find_paths '/home/*/pasarguard')

  local units u
  units="$(remote_run "systemctl list-unit-files --no-pager 2>/dev/null | awk '{print \$1}' | grep -iE 'pasarguard|pasa.?guard' || true" 2>/dev/null || true)"
  while IFS= read -r u; do
    [[ -z "${u}" ]] && continue
    PG_FOUND=1
    PG_SERVICES+=("${u}")
  done <<<"${units}"

  if remote_run "pgrep -af pasarguard >/dev/null 2>&1 || command -v pasarguard >/dev/null 2>&1" >/dev/null 2>&1; then
    PG_FOUND=1
  fi

  if [[ "${PG_FOUND}" -eq 1 ]]; then
    log_success "Pasarguard detected (paths=${#PG_PATHS[@]} services=${#PG_SERVICES[@]})"
  else
    log_info "Pasarguard not detected"
  fi
}

###############################################################################
# detect_pg_node
###############################################################################
detect_pg_node() {
  PGN_FOUND=0
  PGN_PATHS=()
  PGN_SERVICES=()

  local candidates=(
    /opt/pg-node /opt/pgnode /opt/pg_node /usr/local/pg-node
    /var/lib/pg-node /etc/pg-node /etc/pgnode /root/pg-node
  )
  local c u units
  for c in "${candidates[@]}"; do
    if remote_path_exists "${c}"; then
      PGN_FOUND=1
      PGN_PATHS+=("${c}")
    fi
  done

  units="$(remote_run "systemctl list-unit-files --no-pager 2>/dev/null | awk '{print \$1}' | grep -iE 'pg-?node|pgnode' || true" 2>/dev/null || true)"
  while IFS= read -r u; do
    [[ -z "${u}" ]] && continue
    PGN_FOUND=1
    PGN_SERVICES+=("${u}")
  done <<<"${units}"

  if [[ "${PGN_FOUND}" -eq 1 ]]; then
    log_success "pg-node detected (paths=${#PGN_PATHS[@]} services=${#PGN_SERVICES[@]})"
  else
    log_info "pg-node not detected"
  fi
}

###############################################################################
# detect_databases / detect_ssl / detect_vpn / detect_docker
###############################################################################
detect_databases() {
  DB_SQLITE=0; DB_MYSQL=0; DB_MARIADB=0; DB_POSTGRES=0
  remote_cmd_exists sqlite3 && DB_SQLITE=1
  remote_cmd_exists mysql && DB_MYSQL=1
  remote_cmd_exists mysqld && DB_MYSQL=1
  if remote_run "systemctl is-active mariadb >/dev/null 2>&1 || command -v mariadb >/dev/null 2>&1" >/dev/null 2>&1; then
    DB_MARIADB=1; DB_MYSQL=1
  fi
  if remote_cmd_exists psql || remote_run "systemctl is-active postgresql >/dev/null 2>&1" >/dev/null 2>&1; then
    DB_POSTGRES=1
  fi
  log_info "Databases: sqlite=${DB_SQLITE} mysql/mariadb=${DB_MYSQL} postgres=${DB_POSTGRES}"
}

detect_ssl() {
  SSL_LETSENCRYPT=0; SSL_CERTBOT=0; SSL_ACME=0
  remote_path_exists /etc/letsencrypt && SSL_LETSENCRYPT=1
  remote_cmd_exists certbot && SSL_CERTBOT=1
  remote_path_exists /root/.acme.sh && SSL_ACME=1
  remote_cmd_exists acme.sh && SSL_ACME=1
  log_info "SSL: letsencrypt=${SSL_LETSENCRYPT} certbot=${SSL_CERTBOT} acme.sh=${SSL_ACME}"
}

detect_vpn() {
  VPN_WIREGUARD=0; VPN_OPENVPN=0; VPN_GRE=0
  HAS_IPTABLES=0; HAS_NFT=0; HAS_BBR=0
  remote_cmd_exists wg && VPN_WIREGUARD=1
  remote_path_exists /etc/wireguard && VPN_WIREGUARD=1
  remote_cmd_exists openvpn && VPN_OPENVPN=1
  remote_path_exists /etc/openvpn && VPN_OPENVPN=1
  if remote_run "ip tunnel show 2>/dev/null | grep -qiE 'gre|ipip|sit|fou' || ls /etc/systemd/system/*gre* /etc/systemd/system/*tunnel* 2>/dev/null | grep -q ." >/dev/null 2>&1; then
    VPN_GRE=1
  fi
  remote_cmd_exists iptables && HAS_IPTABLES=1
  remote_cmd_exists nft && HAS_NFT=1
  if remote_run "sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr" >/dev/null 2>&1; then
    HAS_BBR=1
  fi
  log_info "VPN/FW: wg=${VPN_WIREGUARD} ovpn=${VPN_OPENVPN} tunnels=${VPN_GRE} iptables=${HAS_IPTABLES} nft=${HAS_NFT} bbr=${HAS_BBR}"
}

detect_docker() {
  DOCKER_FOUND=0
  if remote_cmd_exists docker; then
    if remote_run "docker info >/dev/null 2>&1" >/dev/null 2>&1; then
      DOCKER_FOUND=1
    fi
  fi
  log_info "Docker: found=${DOCKER_FOUND}"
}

###############################################################################
# run_all_detections / load_detection_from_state
###############################################################################
run_all_detections() {
  log_info "Running environment detection on source..."
  detect_pasarguard
  detect_pg_node
  detect_databases
  detect_ssl
  detect_vpn
  detect_docker

  state_set "PG_FOUND" "${PG_FOUND}"
  state_set "PGN_FOUND" "${PGN_FOUND}"
  state_set "DB_SQLITE" "${DB_SQLITE}"
  state_set "DB_MYSQL" "${DB_MYSQL}"
  state_set "DB_MARIADB" "${DB_MARIADB}"
  state_set "DB_POSTGRES" "${DB_POSTGRES}"
  state_set "SSL_LETSENCRYPT" "${SSL_LETSENCRYPT}"
  state_set "SSL_CERTBOT" "${SSL_CERTBOT}"
  state_set "SSL_ACME" "${SSL_ACME}"
  state_set "VPN_WIREGUARD" "${VPN_WIREGUARD}"
  state_set "VPN_OPENVPN" "${VPN_OPENVPN}"
  state_set "VPN_GRE" "${VPN_GRE}"
  state_set "HAS_IPTABLES" "${HAS_IPTABLES}"
  state_set "HAS_NFT" "${HAS_NFT}"
  state_set "HAS_BBR" "${HAS_BBR}"
  state_set "DOCKER_FOUND" "${DOCKER_FOUND}"
  state_set "PG_PATHS" "$(array_join PG_PATHS)"
  state_set "PG_SERVICES" "$(array_join PG_SERVICES)"
  state_set "PGN_PATHS" "$(array_join PGN_PATHS)"
  state_set "PGN_SERVICES" "$(array_join PGN_SERVICES)"
  phase_done "detect"
}

load_detection_from_state() {
  PG_FOUND="$(state_get PG_FOUND 0)"
  PGN_FOUND="$(state_get PGN_FOUND 0)"
  DB_SQLITE="$(state_get DB_SQLITE 0)"
  DB_MYSQL="$(state_get DB_MYSQL 0)"
  DB_MARIADB="$(state_get DB_MARIADB 0)"
  DB_POSTGRES="$(state_get DB_POSTGRES 0)"
  SSL_LETSENCRYPT="$(state_get SSL_LETSENCRYPT 0)"
  SSL_CERTBOT="$(state_get SSL_CERTBOT 0)"
  SSL_ACME="$(state_get SSL_ACME 0)"
  VPN_WIREGUARD="$(state_get VPN_WIREGUARD 0)"
  VPN_OPENVPN="$(state_get VPN_OPENVPN 0)"
  VPN_GRE="$(state_get VPN_GRE 0)"
  HAS_IPTABLES="$(state_get HAS_IPTABLES 0)"
  HAS_NFT="$(state_get HAS_NFT 0)"
  HAS_BBR="$(state_get HAS_BBR 0)"
  DOCKER_FOUND="$(state_get DOCKER_FOUND 0)"
  array_split_to PG_PATHS "$(state_get PG_PATHS)"
  array_split_to PG_SERVICES "$(state_get PG_SERVICES)"
  array_split_to PGN_PATHS "$(state_get PGN_PATHS)"
  array_split_to PGN_SERVICES "$(state_get PGN_SERVICES)"
  log_info "Loaded detection state (PG=${PG_FOUND} PGN=${PGN_FOUND} docker=${DOCKER_FOUND})"
}

#-------------------------------------------------------------------------------
# DATABASES
#-------------------------------------------------------------------------------

###############################################################################
# db_stop_services / db_start_services — quiesce before dump / after restore
###############################################################################
db_stop_services() {
  log_info "Stopping database services for consistent dump..."
  remote_run "systemctl stop mysql mariadb postgresql 2>/dev/null || true" >/dev/null 2>&1 || true
  # Prefer dump while running with --single-transaction; only stop if needed.
  # For dump we keep them running; this helper used before raw file ops only.
}

###############################################################################
# db_dump_all
###############################################################################
db_dump_all() {
  local dump_root="${EXPORT_DIR}/databases"
  mkdir -p "${dump_root}"
  log_info "Dumping databases → ${dump_root}"

  if [[ "${DB_MYSQL}" -eq 1 || "${DB_MARIADB}" -eq 1 ]]; then
    log_info "Dumping MySQL/MariaDB..."
    if remote_run "command -v mysqldump >/dev/null 2>&1" >/dev/null 2>&1; then
      if ! remote_run "mysqldump --all-databases --single-transaction --routines --triggers --events --quick 2>/dev/null | gzip -c" \
           >"${dump_root}/mysql-all.sql.gz"; then
        log_warn "mysqldump failed — check credentials / debian-sys-maint"
      elif [[ -s "${dump_root}/mysql-all.sql.gz" ]]; then
        log_success "MySQL dump OK"
      fi
    fi
  fi

  if [[ "${DB_POSTGRES}" -eq 1 ]]; then
    log_info "Dumping PostgreSQL..."
    if ! remote_run "sudo -u postgres pg_dumpall 2>/dev/null | gzip -c" \
         >"${dump_root}/postgres-all.dump.gz"; then
      log_warn "pg_dumpall failed"
    elif [[ -s "${dump_root}/postgres-all.dump.gz" ]]; then
      log_success "PostgreSQL dump OK"
    fi
  fi

  if [[ "${DB_SQLITE}" -eq 1 ]]; then
    log_info "Collecting SQLite databases..."
    local sqlite_list="${dump_root}/sqlite-files.txt"
    remote_run "find /var /opt /usr/local /home /srv /root -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) 2>/dev/null | head -n 5000" \
      >"${sqlite_list}" 2>/dev/null || true
    mkdir -p "${dump_root}/sqlite"
    local dbfile rel
    while IFS= read -r dbfile; do
      [[ -z "${dbfile}" ]] && continue
      rel="${dbfile#/}"
      mkdir -p "${dump_root}/sqlite/$(dirname "${rel}")"
      if is_local_source; then
        cp -a "${dbfile}" "${dump_root}/sqlite/${rel}" 2>/dev/null || true
      else
        rsync -a -e "$(rsh_cmd | sed 's/[[:space:]]*$//')" \
          "$(remote_host_spec):${dbfile}" "${dump_root}/sqlite/${rel}" 2>/dev/null || true
      fi
    done <"${sqlite_list}"
    log_success "SQLite collection finished"
  fi

  phase_done "db_dump"
}

###############################################################################
# db_restore_all / db_verify
###############################################################################
db_restore_all() {
  local dump_root="${EXPORT_DIR}/databases"
  [[ -d "${dump_root}" ]] || { log_warn "No database dumps found"; phase_done "db_restore"; return 0; }
  log_info "Restoring databases"

  if [[ -f "${dump_root}/mysql-all.sql.gz" ]]; then
    if command -v mysql >/dev/null 2>&1; then
      systemctl start mysql 2>/dev/null || systemctl start mariadb 2>/dev/null || true
      gunzip -c "${dump_root}/mysql-all.sql.gz" | mysql 2>/dev/null || log_warn "MySQL restore reported errors"
      log_success "MySQL restore attempted"
    else
      log_warn "mysql client missing on destination"
    fi
  fi

  if [[ -f "${dump_root}/postgres-all.dump.gz" ]]; then
    if command -v psql >/dev/null 2>&1; then
      systemctl start postgresql 2>/dev/null || true
      gunzip -c "${dump_root}/postgres-all.dump.gz" | sudo -u postgres psql 2>/dev/null || log_warn "PostgreSQL restore reported errors"
      log_success "PostgreSQL restore attempted"
    else
      log_warn "psql missing on destination"
    fi
  fi

  if [[ -d "${dump_root}/sqlite" ]]; then
    rsync -aAXH "${dump_root}/sqlite/" / || true
    log_success "SQLite files restored"
  fi

  phase_done "db_restore"
}

db_verify() {
  log_info "Verifying databases..."
  local ok=0 fail=0
  if command -v mysql >/dev/null 2>&1; then
    if mysql -e "SELECT 1" >/dev/null 2>&1; then
      log_success "MySQL OK"; ok=$((ok + 1))
    else
      log_warn "MySQL FAILED"; fail=$((fail + 1))
    fi
  fi
  if command -v psql >/dev/null 2>&1; then
    if sudo -u postgres psql -c "SELECT 1" >/dev/null 2>&1; then
      log_success "PostgreSQL OK"; ok=$((ok + 1))
    else
      log_warn "PostgreSQL FAILED"; fail=$((fail + 1))
    fi
  fi
  if command -v sqlite3 >/dev/null 2>&1 && [[ -f "${EXPORT_DIR}/databases/sqlite-files.txt" ]]; then
    local bad=0 f
    while IFS= read -r f; do
      [[ -z "${f}" || ! -f "${f}" ]] && continue
      sqlite3 "${f}" "PRAGMA integrity_check;" 2>/dev/null | grep -q "^ok$" || bad=$((bad + 1))
    done <"${EXPORT_DIR}/databases/sqlite-files.txt"
    if [[ "${bad}" -eq 0 ]]; then
      log_success "SQLite OK"; ok=$((ok + 1))
    else
      log_warn "SQLite issues: ${bad}"; fail=$((fail + 1))
    fi
  fi
  log_info "Database verify: ok=${ok} fail=${fail}"
}

#-------------------------------------------------------------------------------
# SSL / PASARGUARD / PG-NODE
#-------------------------------------------------------------------------------

migrate_ssl() {
  log_info "Migrating SSL / ACME"
  local paths=(
    /etc/letsencrypt /etc/ssl /etc/nginx/ssl /etc/apache2/ssl /etc/httpd/ssl
    /root/.acme.sh /var/lib/letsencrypt /etc/certbot
  )
  local p match
  for p in "${paths[@]}"; do
    if remote_path_exists "${p}"; then
      log_info "SSL sync: ${p}"
      if remote_run "test -d $(printf '%q' "${p}")" >/dev/null 2>&1; then
        rsync_transfer "${p%/}/" "${p%/}/"
      else
        rsync_transfer "${p}" "$(dirname "${p}")/"
      fi
    fi
  done
  while IFS= read -r match; do
    [[ -z "${match}" ]] && continue
    rsync_transfer "${match%/}/" "${match%/}/"
  done < <(remote_find_paths '/home/*/.acme.sh')

  local u
  for u in certbot.timer certbot.service; do
    if remote_path_exists "/etc/systemd/system/${u}"; then
      rsync_transfer "/etc/systemd/system/${u}" "/etc/systemd/system/" || true
    fi
  done
  phase_done "ssl"
  log_success "SSL migration complete"
}

migrate_pasarguard() {
  if [[ "${PG_FOUND}" -ne 1 ]]; then
    log_info "Pasarguard skip (not found)"
    phase_done "pasarguard"
    return 0
  fi
  log_info "Migrating Pasarguard..."
  local p
  for p in "${PG_PATHS[@]+"${PG_PATHS[@]}"}"; do
    [[ -z "${p}" ]] && continue
    rsync_transfer "${p%/}/" "${p%/}/"
  done
  local extra=(
    /etc/nginx/sites-available /etc/nginx/sites-enabled /etc/nginx/conf.d
    /etc/apache2/sites-available /etc/apache2/sites-enabled /etc/apache2/conf-available
    /etc/php
  )
  for p in "${extra[@]}"; do
    remote_path_exists "${p}" && rsync_transfer "${p%/}/" "${p%/}/" || true
  done
  for p in "${PG_SERVICES[@]+"${PG_SERVICES[@]}"}"; do
    [[ -z "${p}" ]] && continue
    remote_path_exists "/etc/systemd/system/${p}" && \
      rsync_transfer "/etc/systemd/system/${p}" "/etc/systemd/system/" || true
  done
  systemctl daemon-reload 2>/dev/null || true
  for p in "${PG_SERVICES[@]+"${PG_SERVICES[@]}"}"; do
    [[ -z "${p}" ]] && continue
    systemctl enable --now "${p}" 2>/dev/null || systemctl restart "${p}" 2>/dev/null || true
  done
  phase_done "pasarguard"
  log_success "Pasarguard migration complete"
}

migrate_pg_node() {
  if [[ "${PGN_FOUND}" -ne 1 ]]; then
    log_info "pg-node skip (not found)"
    phase_done "pg_node"
    return 0
  fi
  log_info "Migrating pg-node..."
  local p
  for p in "${PGN_PATHS[@]+"${PGN_PATHS[@]}"}"; do
    [[ -z "${p}" ]] && continue
    rsync_transfer "${p%/}/" "${p%/}/"
  done
  for p in "${PGN_SERVICES[@]+"${PGN_SERVICES[@]}"}"; do
    [[ -z "${p}" ]] && continue
    remote_path_exists "/etc/systemd/system/${p}" && \
      rsync_transfer "/etc/systemd/system/${p}" "/etc/systemd/system/" || true
  done
  systemctl daemon-reload 2>/dev/null || true
  for p in "${PGN_SERVICES[@]+"${PGN_SERVICES[@]}"}"; do
    [[ -z "${p}" ]] && continue
    systemctl enable --now "${p}" 2>/dev/null || systemctl restart "${p}" 2>/dev/null || true
  done
  phase_done "pg_node"
  log_success "pg-node migration complete"
}

#-------------------------------------------------------------------------------
# VPN / FIREWALL
#-------------------------------------------------------------------------------

migrate_vpn() {
  log_info "Migrating VPN / tunnel / firewall"
  local paths=(
    /etc/wireguard /etc/openvpn /etc/iptables /etc/nftables.conf /etc/nftables.d
    /etc/sysctl.conf /etc/sysctl.d /etc/iproute2
    /etc/network/if-up.d /etc/network/if-down.d
  )
  local p
  for p in "${paths[@]}"; do
    if remote_path_exists "${p}"; then
      if remote_run "test -d $(printf '%q' "${p}")" >/dev/null 2>&1; then
        rsync_transfer "${p%/}/" "${p%/}/" || true
      else
        rsync_transfer "${p}" "$(dirname "${p}")/" || true
      fi
    fi
  done

  mkdir -p "${EXPORT_DIR}/firewall"
  if [[ "${HAS_IPTABLES}" -eq 1 ]]; then
    remote_run "iptables-save 2>/dev/null" >"${EXPORT_DIR}/firewall/iptables.rules" || true
    remote_run "ip6tables-save 2>/dev/null" >"${EXPORT_DIR}/firewall/ip6tables.rules" || true
  fi
  if [[ "${HAS_NFT}" -eq 1 ]]; then
    remote_run "nft list ruleset 2>/dev/null" >"${EXPORT_DIR}/firewall/nftables.rules" || true
  fi
  remote_run "ip rule show 2>/dev/null" >"${EXPORT_DIR}/firewall/ip-rules.txt" || true
  remote_run "ip route show table all 2>/dev/null" >"${EXPORT_DIR}/firewall/ip-routes.txt" || true
  remote_run "ip tunnel show 2>/dev/null; ip -d link show type gre 2>/dev/null; ip -d link show type sit 2>/dev/null; ip -d link show type ipip 2>/dev/null; ip -d link show type vxlan 2>/dev/null; ip -d link show type fou 2>/dev/null" \
    >"${EXPORT_DIR}/firewall/tunnels.txt" || true

  if [[ -s "${EXPORT_DIR}/firewall/iptables.rules" ]] && command -v iptables-restore >/dev/null 2>&1; then
    log_info "Applying iptables on destination"
    iptables-restore <"${EXPORT_DIR}/firewall/iptables.rules" || log_warn "iptables-restore errors"
  fi
  if [[ -s "${EXPORT_DIR}/firewall/nftables.rules" ]] && command -v nft >/dev/null 2>&1; then
    log_info "Applying nftables on destination"
    nft -f "${EXPORT_DIR}/firewall/nftables.rules" 2>/dev/null || log_warn "nft apply errors"
  fi

  if [[ "${HAS_BBR}" -eq 1 ]]; then
    modprobe tcp_bbr 2>/dev/null || true
    sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 || true
    sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1 || true
  fi

  if [[ "${VPN_WIREGUARD}" -eq 1 ]]; then
    systemctl enable --now wg-quick.target 2>/dev/null || true
    local iface name
    # Safe without nullglob
    if compgen -G "/etc/wireguard/*.conf" >/dev/null 2>&1; then
      for iface in /etc/wireguard/*.conf; do
        [[ -f "${iface}" ]] || continue
        name="$(basename "${iface}" .conf)"
        systemctl enable --now "wg-quick@${name}" 2>/dev/null || true
      done
    fi
  fi
  if [[ "${VPN_OPENVPN}" -eq 1 ]]; then
    systemctl enable --now openvpn.service 2>/dev/null || true
  fi

  remote_run "bash -c 'shopt -s nullglob; printf \"%s\\n\" /etc/systemd/system/*tunnel* /etc/systemd/system/*gre* /etc/systemd/system/*vxlan* /etc/systemd/system/*ipip*'" \
    >"${EXPORT_DIR}/firewall/tunnel-units.txt" 2>/dev/null || true
  local unit_path
  while IFS= read -r unit_path; do
    [[ -z "${unit_path}" || "${unit_path}" == *'*'* ]] && continue
    rsync_transfer "${unit_path}" /etc/systemd/system/ || true
  done <"${EXPORT_DIR}/firewall/tunnel-units.txt"
  systemctl daemon-reload 2>/dev/null || true

  phase_done "vpn"
  log_success "VPN / firewall migration complete"
}

#-------------------------------------------------------------------------------
# DOCKER
#-------------------------------------------------------------------------------

migrate_docker() {
  if [[ "${DOCKER_FOUND}" -ne 1 ]]; then
    log_info "Docker skip (not found)"
    phase_done "docker"
    return 0
  fi
  log_info "Migrating Docker artifacts"
  local droot="${EXPORT_DIR}/docker"
  mkdir -p "${droot}/images" "${droot}/containers" "${droot}/volumes" "${droot}/compose"

  local images img safe
  images="$(remote_run "docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -v '<none>' || true" 2>/dev/null || true)"
  while IFS= read -r img; do
    [[ -z "${img}" ]] && continue
    safe="$(printf '%s' "${img}" | tr '/:' '__')"
    log_verbose "Export image ${img}"
    remote_run "docker save $(printf '%q' "${img}") | gzip -c" \
      >"${droot}/images/${safe}.tar.gz" 2>/dev/null || log_warn "Failed to save ${img}"
  done <<<"${images}"

  remote_run "docker ps -a --format '{{.ID}} {{.Names}}' 2>/dev/null || true" \
    >"${droot}/containers/list.txt" 2>/dev/null || true
  remote_run "docker inspect \$(docker ps -aq 2>/dev/null) 2>/dev/null || true" \
    >"${droot}/containers/inspect.json" 2>/dev/null || true

  local vols vol
  vols="$(remote_run "docker volume ls -q 2>/dev/null || true" 2>/dev/null || true)"
  while IFS= read -r vol; do
    [[ -z "${vol}" ]] && continue
    # Use docker itself as helper image (no alpine pull dependency if docker present)
    remote_run "docker run --rm -v $(printf '%q' "${vol}"):/v -v /var/tmp:/backup $(printf '%q' "busybox") tar czf /backup/vol-${vol}.tgz -C /v . 2>/dev/null || docker run --rm -v $(printf '%q' "${vol}"):/v -v /var/tmp:/backup $(printf '%q' "alpine") tar czf /backup/vol-${vol}.tgz -C /v . 2>/dev/null" \
      >/dev/null 2>&1 || true
    if is_local_source; then
      mv "/var/tmp/vol-${vol}.tgz" "${droot}/volumes/" 2>/dev/null || true
    else
      rsync -a -e "$(rsh_cmd | sed 's/[[:space:]]*$//')" \
        "$(remote_host_spec):/var/tmp/vol-${vol}.tgz" "${droot}/volumes/" 2>/dev/null || true
      remote_run "rm -f /var/tmp/vol-${vol}.tgz" >/dev/null 2>&1 || true
    fi
  done <<<"${vols}"

  remote_run "find /opt /srv /home /root /var/lib/docker -type f \( -name 'docker-compose.yml' -o -name 'docker-compose.yaml' -o -name 'compose.yml' -o -name 'compose.yaml' \) 2>/dev/null | head -n 200" \
    >"${droot}/compose/paths.txt" 2>/dev/null || true
  local cpath rel
  while IFS= read -r cpath; do
    [[ -z "${cpath}" ]] && continue
    rel="${cpath#/}"
    mkdir -p "${droot}/compose/$(dirname "${rel}")"
    if is_local_source; then
      cp -a "${cpath}" "${droot}/compose/${rel}" 2>/dev/null || true
    else
      rsync -a -e "$(rsh_cmd | sed 's/[[:space:]]*$//')" \
        "$(remote_host_spec):${cpath}" "${droot}/compose/${rel}" 2>/dev/null || true
    fi
  done <"${droot}/compose/paths.txt"

  if ! command -v docker >/dev/null 2>&1; then
    log_warn "Docker not on destination — artifacts kept under ${droot}"
    phase_done "docker"
    return 0
  fi

  local f vname
  for f in "${droot}/images"/*.tar.gz; do
    [[ -f "${f}" ]] || continue
    gunzip -c "${f}" | docker load || log_warn "Failed to load ${f}"
  done
  if compgen -G "${droot}/volumes/vol-*.tgz" >/dev/null 2>&1; then
    for f in "${droot}/volumes"/vol-*.tgz; do
      [[ -f "${f}" ]] || continue
      vname="$(basename "${f}" .tgz)"; vname="${vname#vol-}"
      docker volume create "${vname}" >/dev/null 2>&1 || true
      docker run --rm -v "${vname}:/v" -v "${droot}/volumes:/backup" busybox \
        tar xzf "/backup/$(basename "${f}")" -C /v 2>/dev/null || \
      docker run --rm -v "${vname}:/v" -v "${droot}/volumes:/backup" alpine \
        tar xzf "/backup/$(basename "${f}")" -C /v 2>/dev/null || log_warn "Volume restore failed: ${vname}"
    done
  fi
  while IFS= read -r cpath; do
    [[ -z "${cpath}" ]] && continue
    rel="${cpath#/}"
    if [[ -f "${droot}/compose/${rel}" ]]; then
      mkdir -p "$(dirname "${cpath}")"
      cp -a "${droot}/compose/${rel}" "${cpath}"
    fi
  done <"${droot}/compose/paths.txt"

  phase_done "docker"
  log_success "Docker migration complete"
}

#-------------------------------------------------------------------------------
# USERS / CRON / SERVICES / FILESYSTEM
#-------------------------------------------------------------------------------

migrate_users() {
  log_info "Migrating users, groups, sudo, SSH"
  mkdir -p "${EXPORT_DIR}/users"
  local f
  for f in /etc/passwd /etc/shadow /etc/group /etc/gshadow /etc/subuid /etc/subgid; do
    if remote_path_exists "${f}"; then
      if is_local_source; then
        cp -a "${f}" "${EXPORT_DIR}/users/"
      else
        rsync -a -e "$(rsh_cmd | sed 's/[[:space:]]*$//')" \
          "$(remote_host_spec):${f}" "${EXPORT_DIR}/users/" || true
      fi
    fi
  done

  # Merge UID/GID >= 1000 from source
  if [[ -f "${EXPORT_DIR}/users/passwd" ]]; then
    local line uname uid tmp
    while IFS= read -r line; do
      uname="$(echo "${line}" | cut -d: -f1)"
      uid="$(echo "${line}" | cut -d: -f3)"
      [[ "${uid}" =~ ^[0-9]+$ ]] || continue
      [[ "${uid}" -ge 1000 ]] || continue
      if ! getent passwd "${uname}" >/dev/null 2>&1; then
        echo "${line}" >>/etc/passwd
      else
        tmp="$(mktemp)"
        awk -F: -v u="${uname}" -v l="${line}" 'BEGIN{OFS=FS} $1==u{print l; next} {print}' /etc/passwd >"${tmp}"
        cat "${tmp}" >/etc/passwd
        rm -f "${tmp}"
      fi
    done <"${EXPORT_DIR}/users/passwd"
  fi

  if [[ -f "${EXPORT_DIR}/users/shadow" ]]; then
    local line uname uid tmp
    while IFS= read -r line; do
      uname="$(echo "${line}" | cut -d: -f1)"
      uid="$(getent passwd "${uname}" 2>/dev/null | cut -d: -f3 || true)"
      [[ -n "${uid}" && "${uid}" -ge 1000 ]] || continue
      if grep -q "^${uname}:" /etc/shadow 2>/dev/null; then
        tmp="$(mktemp)"
        awk -F: -v u="${uname}" -v l="${line}" 'BEGIN{OFS=FS} $1==u{print l; next} {print}' /etc/shadow >"${tmp}"
        cat "${tmp}" >/etc/shadow
        rm -f "${tmp}"
      else
        echo "${line}" >>/etc/shadow
      fi
    done <"${EXPORT_DIR}/users/shadow"
    chmod 640 /etc/shadow
  fi

  if [[ -f "${EXPORT_DIR}/users/group" ]]; then
    local line gname gid
    while IFS= read -r line; do
      gname="$(echo "${line}" | cut -d: -f1)"
      gid="$(echo "${line}" | cut -d: -f3)"
      [[ "${gid}" =~ ^[0-9]+$ ]] || continue
      [[ "${gid}" -ge 1000 ]] || continue
      getent group "${gname}" >/dev/null 2>&1 || echo "${line}" >>/etc/group
    done <"${EXPORT_DIR}/users/group"
  fi

  if remote_path_exists /etc/sudoers; then
    rsync_transfer /etc/sudoers /etc/ || true
  fi
  remote_path_exists /etc/sudoers.d && rsync_transfer /etc/sudoers.d/ /etc/sudoers.d/ || true
  remote_path_exists /etc/ssh && rsync_transfer /etc/ssh/ /etc/ssh/ || true
  rsync_paths /root /home

  phase_done "users"
  log_success "Users / SSH migration complete"
}

migrate_cron() {
  log_info "Migrating cron and timers"
  rsync_paths \
    /etc/crontab /etc/cron.d /etc/cron.daily /etc/cron.hourly \
    /etc/cron.weekly /etc/cron.monthly /var/spool/cron /var/spool/cron/crontabs

  remote_run "bash -c 'shopt -s nullglob; printf \"%s\\n\" /etc/systemd/system/*.timer'" \
    >"${EXPORT_DIR}/timer-units.txt" 2>/dev/null || true
  local t svc
  while IFS= read -r t; do
    [[ -z "${t}" || "${t}" == *'*'* ]] && continue
    rsync_transfer "${t}" /etc/systemd/system/ || true
    svc="${t%.timer}.service"
    remote_path_exists "${svc}" && rsync_transfer "${svc}" /etc/systemd/system/ || true
  done <"${EXPORT_DIR}/timer-units.txt"
  systemctl daemon-reload 2>/dev/null || true
  phase_done "cron"
  log_success "Cron / timers migration complete"
}

migrate_services() {
  log_info "Migrating systemd services"
  remote_run "systemctl list-unit-files --state=enabled --no-pager 2>/dev/null || true" \
    >"${EXPORT_DIR}/enabled-units.txt" 2>/dev/null || true
  rsync_paths /etc/systemd
  systemctl daemon-reload 2>/dev/null || true

  local line unit
  while IFS= read -r line; do
    unit="$(echo "${line}" | awk '{print $1}')"
    [[ "${unit}" == *.service || "${unit}" == *.timer || "${unit}" == *.socket ]] || continue
    case "${unit}" in
      networking.service|NetworkManager.service|systemd-networkd.service|netplan*.service) continue ;;
    esac
    if systemctl cat "${unit}" >/dev/null 2>&1; then
      systemctl enable "${unit}" 2>/dev/null || true
    fi
  done <"${EXPORT_DIR}/enabled-units.txt"

  phase_done "services"
  log_success "Services migration complete"
}

migrate_filesystem() {
  log_info "Starting full filesystem sync (high fidelity)"
  local trees=(/etc /opt /usr/local /root /home /var /srv /usr/share)
  local tree phase_key
  remote_path_exists /data && trees+=(/data)
  remote_path_exists /www && trees+=(/www)
  remote_path_exists /apps && trees+=(/apps)

  for tree in "${trees[@]}"; do
    phase_key="fs_$(printf '%s' "${tree}" | tr '/' '_')"
    if phase_is_done "${phase_key}"; then
      log_info "Skip already-synced: ${tree}"
      continue
    fi
    if remote_path_exists "${tree}"; then
      log_info "Filesystem sync: ${tree}"
      rsync_transfer "${tree%/}/" "${tree%/}/" \
        --exclude="/var/lib/docker/overlay2/**" \
        --exclude="/var/lib/docker/containers/**" \
        --exclude="/var/cache/**" \
        --exclude="/var/log/journal/**"
      phase_done "${phase_key}"
    fi
  done

  network_restore_dest
  phase_done "filesystem"
  log_success "Filesystem sync complete"
}

#-------------------------------------------------------------------------------
# VERIFY
#-------------------------------------------------------------------------------

verify_migration() {
  log_info "════════════ VERIFICATION REPORT ════════════"
  local report="${LOG_DIR}/verify-$(date +%Y%m%d-%H%M%S).txt"
  {
    echo "Roman Server Migrator — Verification"
    echo "Date: $(date -Iseconds 2>/dev/null || date)"
    echo "Hostname: $(hostname)"
    echo
  } >"${report}"

  local pass=0 fail=0

  _vcheck() {
    local name="$1" cmd="$2"
    if eval "${cmd}" >/dev/null 2>&1; then
      echo "[PASS] ${name}" | tee -a "${report}"
      log_success "VERIFY ${name}"
      pass=$((pass + 1))
    else
      echo "[FAIL] ${name}" | tee -a "${report}"
      log_warn "VERIFY FAIL: ${name}"
      fail=$((fail + 1))
    fi
  }

  _vcheck "systemd running" "pidof systemd || pidof /sbin/init"
  _vcheck "disk writable" "test -w /"
  _vcheck "SSH service" "systemctl is-active ssh || systemctl is-active sshd"

  local failed_units
  failed_units="$(systemctl --failed --no-pager --plain 2>/dev/null | awk 'NR>1 && NF{print $1}' | wc -l || echo 0)"
  echo "Failed systemd units: ${failed_units}" | tee -a "${report}"
  if [[ "${failed_units}" -eq 0 ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); fi

  { echo; echo "=== Disk Usage ==="; df -hT; } | tee -a "${report}"
  db_verify | tee -a "${report}" || true

  if [[ -d /etc/letsencrypt/live ]]; then
    local cert
    while IFS= read -r cert; do
      [[ -z "${cert}" ]] && continue
      if openssl x509 -in "${cert}" -noout -checkend 86400 >/dev/null 2>&1; then
        echo "[PASS] SSL valid: ${cert}" | tee -a "${report}"
        pass=$((pass + 1))
      else
        echo "[FAIL] SSL invalid/expiring: ${cert}" | tee -a "${report}"
        fail=$((fail + 1))
      fi
    done < <(find /etc/letsencrypt/live -name fullchain.pem 2>/dev/null | head -n 50)
  fi

  command -v iptables >/dev/null 2>&1 && { iptables -L -n 2>/dev/null | head -n 20 || true; } | tee -a "${report}" || true
  command -v nft >/dev/null 2>&1 && { nft list ruleset 2>/dev/null | head -n 40 || true; } | tee -a "${report}" || true
  command -v wg >/dev/null 2>&1 && { echo "=== WireGuard ==="; wg show 2>/dev/null || true; } | tee -a "${report}" || true
  ip tunnel show 2>/dev/null | tee -a "${report}" || true

  local s
  for s in "${PG_SERVICES[@]+"${PG_SERVICES[@]}"}"; do
    [[ -z "${s}" ]] && continue
    _vcheck "Pasarguard ${s}" "systemctl is-active ${s}"
  done
  for s in "${PGN_SERVICES[@]+"${PGN_SERVICES[@]}"}"; do
    [[ -z "${s}" ]] && continue
    _vcheck "pg-node ${s}" "systemctl is-active ${s}"
  done

  {
    echo; echo "=== Checksums (sample) ==="
    for f in /etc/passwd /etc/group /etc/ssh/sshd_config /etc/sysctl.conf; do
      [[ -f "${f}" ]] && sha256sum "${f}"
    done
  } | tee -a "${report}"

  echo | tee -a "${report}"
  echo "RESULT: pass=${pass} fail=${fail}" | tee -a "${report}"
  log_info "Verification report: ${report}"
  [[ "${fail}" -gt 0 ]] && { log_warn "Verification: ${fail} failure(s)"; return 1; }
  log_success "Verification passed"
  return 0
}

#-------------------------------------------------------------------------------
# BACKUP / RESTORE / INCREMENTAL
#-------------------------------------------------------------------------------

do_backup() {
  local stamp dest
  stamp="$(date +%Y%m%d-%H%M%S)"
  dest="${BACKUP_DIR}/backup-${stamp}"
  mkdir -p "${dest}"
  log_info "Creating backup → ${dest}"

  local t name
  for t in /etc /opt /usr/local /root /home /srv /var/spool/cron; do
    [[ -e "${t}" ]] || continue
    name="$(printf '%s' "${t}" | tr '/' '_')"
    tar --xattrs --acls -C / -czf "${dest}/${name}.tar.gz" "${t#/}" 2>/dev/null || \
      tar -C / -czf "${dest}/${name}.tar.gz" "${t#/}" || log_warn "Backup failed: ${t}"
  done

  local saved_src="${SRC_HOST}"
  SRC_HOST="localhost"
  detect_databases
  EXPORT_DIR="${dest}/exports"
  mkdir -p "${EXPORT_DIR}"
  db_dump_all || true
  SRC_HOST="${saved_src}"
  EXPORT_DIR="${WORK_DIR}/exports"

  sha256sum "${dest}"/*.tar.gz >"${dest}/SHA256SUMS" 2>/dev/null || true
  log_success "Backup complete: ${dest}"
  echo "${dest}"
}

do_restore() {
  local src_backup="${1:-}"
  if [[ -z "${src_backup}" ]]; then
    echo
    printf '%sAvailable backups:%s\n' "${C_BOLD}" "${C_RESET}"
    local i=1 d
    local -a list=()
    for d in "${BACKUP_DIR}"/backup-*; do
      [[ -d "${d}" ]] || continue
      list+=("${d}")
      printf '  %d) %s\n' "${i}" "${d}"
      i=$((i + 1))
    done
    ((${#list[@]})) || die "No backups in ${BACKUP_DIR}"
    local sel
    read -r -p "Select backup number: " sel
    src_backup="${list[$((sel - 1))]:-}"
  fi
  [[ -d "${src_backup}" ]] || die "Backup not found: ${src_backup}"

  log_warn "Restoring from ${src_backup}"
  local conf
  read -r -p "Type RESTORE to confirm: " conf
  [[ "${conf}" == "RESTORE" ]] || die "Restore aborted"

  network_snapshot_dest
  MIGRATION_ACTIVE=1
  rollback_create

  local archive
  for archive in "${src_backup}"/*.tar.gz; do
    [[ -f "${archive}" ]] || continue
    log_info "Extracting $(basename "${archive}")"
    tar --xattrs --acls -C / -xzf "${archive}" 2>/dev/null || tar -C / -xzf "${archive}"
  done
  if [[ -d "${src_backup}/exports/databases" ]]; then
    EXPORT_DIR="${src_backup}/exports"
    db_restore_all || true
    EXPORT_DIR="${WORK_DIR}/exports"
  fi
  network_restore_dest
  systemctl daemon-reload 2>/dev/null || true
  rm -f "${STATE_DIR}/.rollback_pending"
  MIGRATION_ACTIVE=0
  log_success "Restore complete"
}

do_incremental_sync() {
  prompt_connection
  test_ssh
  acquire_lock
  network_snapshot_dest
  MIGRATION_ACTIVE=1
  log_info "Incremental sync starting..."
  migrate_filesystem
  network_restore_dest
  MIGRATION_ACTIVE=0
  rm -f "${STATE_DIR}/.rollback_pending"
  log_success "Incremental sync complete"
}

#-------------------------------------------------------------------------------
# FULL MIGRATION / RESUME
#-------------------------------------------------------------------------------

###############################################################################
# _run_pipeline — shared phase runner (skips completed phases)
###############################################################################
_run_pipeline() {
  if phase_is_done "detect"; then
    load_detection_from_state
  else
    run_all_detections
  fi
  phase_is_done "db_dump"    || db_dump_all
  phase_is_done "filesystem" || migrate_filesystem
  phase_is_done "ssl"        || migrate_ssl
  phase_is_done "pasarguard" || migrate_pasarguard
  phase_is_done "pg_node"    || migrate_pg_node
  phase_is_done "vpn"        || migrate_vpn
  phase_is_done "docker"     || migrate_docker
  phase_is_done "users"      || migrate_users
  phase_is_done "cron"       || migrate_cron
  phase_is_done "services"   || migrate_services
  phase_is_done "db_restore" || db_restore_all

  network_restore_dest
  systemctl daemon-reload 2>/dev/null || true
  systemctl restart nginx 2>/dev/null || true
  systemctl restart apache2 2>/dev/null || true
  systemctl restart mysql 2>/dev/null || systemctl restart mariadb 2>/dev/null || true
  systemctl restart postgresql 2>/dev/null || true

  verify_migration || log_warn "Verification reported issues — review logs"
}

do_full_migration() {
  log_info "════════════ FULL SERVER MIGRATION ════════════"
  prompt_connection
  test_ssh
  acquire_lock

  state_set "migration_mode" "full"
  state_set "migration_started" "$(date -Iseconds 2>/dev/null || date)"
  state_set "status" "running"

  network_snapshot_dest
  rollback_create
  MIGRATION_ACTIVE=1

  _run_pipeline

  rm -f "${STATE_DIR}/.rollback_pending"
  MIGRATION_ACTIVE=0
  state_set "status" "completed"
  state_set "migration_finished" "$(date -Iseconds 2>/dev/null || date)"
  log_success "Full server migration COMPLETED"
}

do_resume() {
  [[ -f "${STATE_FILE}" ]] || die "No migration state found — nothing to resume"
  log_info "Resuming interrupted migration..."
  load_connection_from_state
  test_ssh
  acquire_lock

  log_info "Previous status=$(state_get status) last_phase=$(state_get last_phase)"
  state_set "status" "running"
  MIGRATION_ACTIVE=1

  _run_pipeline

  rm -f "${STATE_DIR}/.rollback_pending"
  MIGRATION_ACTIVE=0
  state_set "status" "completed"
  state_set "migration_finished" "$(date -Iseconds 2>/dev/null || date)"
  log_success "Resumed migration COMPLETED"
}

#-------------------------------------------------------------------------------
# LOGS / TUI
#-------------------------------------------------------------------------------

show_logs() {
  echo
  printf '%s%s── Logs ──%s\n' "${C_BOLD}" "${C_CYAN}" "${C_RESET}"
  [[ -d "${LOG_DIR}" ]] || { echo "No logs yet."; return 0; }
  local -a files=()
  local f i=1
  while IFS= read -r f; do
    files+=("${f}")
    printf '  %d) %s (%s)\n' "${i}" "$(basename "${f}")" "$(du -h "${f}" 2>/dev/null | awk '{print $1}')"
    i=$((i + 1))
  done < <(find "${LOG_DIR}" -type f \( -name '*.log' -o -name 'verify-*.txt' \) 2>/dev/null | sort -r)

  ((${#files[@]})) || { echo "No log files."; return 0; }
  local sel target="${files[0]}"
  read -r -p "Select log (Enter=latest): " sel
  if [[ -n "${sel}" && "${sel}" =~ ^[0-9]+$ ]]; then
    target="${files[$((sel - 1))]:-${files[0]}}"
  fi
  echo
  echo "──── ${target} (last 80 lines) ────"
  tail -n 80 "${target}"
  echo
  local follow
  read -r -p "Follow live? [y/N]: " follow
  [[ "${follow}" =~ ^[Yy]$ ]] && tail -f "${target}"
}

banner() {
  clear 2>/dev/null || true
  cat <<EOF

${C_BOLD}${C_CYAN}╔══════════════════════════════════════════════════════════╗
║           Roman Server Migrator  v${SCRIPT_VERSION}                 ║
║     Production Ubuntu Server Migration Utility           ║
╚══════════════════════════════════════════════════════════╝${C_RESET}
  ${C_DIM}Logs: ${LOG_DIR}   State: ${STATE_DIR}${C_RESET}

EOF
}

main_menu() {
  local choice _
  while true; do
    banner
    cat <<EOF
  ${C_BOLD}1)${C_RESET} Full Server Migration
  ${C_BOLD}2)${C_RESET} Incremental Sync
  ${C_BOLD}3)${C_RESET} Backup
  ${C_BOLD}4)${C_RESET} Restore
  ${C_BOLD}5)${C_RESET} Verify
  ${C_BOLD}6)${C_RESET} Resume Interrupted Migration
  ${C_BOLD}7)${C_RESET} Logs
  ${C_BOLD}8)${C_RESET} Exit

EOF
    read -r -p "  Select option [1-8]: " choice
    case "${choice}" in
      1) do_full_migration; read -r -p "Press Enter..." _ ;;
      2) do_incremental_sync; read -r -p "Press Enter..." _ ;;
      3) do_backup; read -r -p "Press Enter..." _ ;;
      4) do_restore; read -r -p "Press Enter..." _ ;;
      5)
        detect_pasarguard 2>/dev/null || true
        detect_pg_node 2>/dev/null || true
        detect_databases 2>/dev/null || true
        verify_migration || true
        read -r -p "Press Enter..." _
        ;;
      6) do_resume; read -r -p "Press Enter..." _ ;;
      7) show_logs; read -r -p "Press Enter..." _ ;;
      8) log_info "Exit"; exit 0 ;;
      *) echo "Invalid option"; sleep 1 ;;
    esac
  done
}

#-------------------------------------------------------------------------------
# CLI
#-------------------------------------------------------------------------------

usage() {
  cat <<EOF
${SCRIPT_NAME} v${SCRIPT_VERSION}

Usage: $(basename "$0") [OPTIONS] [COMMAND]

Commands:
  menu                Interactive TUI (default)
  full                Full server migration
  incremental         Incremental filesystem sync
  backup              Create local backup archive
  restore [PATH]      Restore from backup
  verify              Run verification checks
  resume              Resume interrupted migration
  logs                Show logs
  rollback            Restore pre-migration snapshot

Options:
  -v, --verbose       Verbose output
  -d, --debug         Debug output
  -n, --dry-run       Pass --dry-run to rsync
  -j, --jobs N        Parallelism hint (default: ${PARALLEL_JOBS})
  -s, --source HOST   Source host
  -u, --user USER     SSH user (default: root)
  -p, --port PORT     SSH port (default: 22)
  -i, --identity KEY  SSH private key
  -h, --help          Show help
  --version           Show version

Examples:
  sudo ./server-migrator.sh
  sudo ./server-migrator.sh full -s 10.0.0.5 -i ~/.ssh/id_rsa -v
  sudo ./server-migrator.sh resume

EOF
}

parse_args() {
  COMMAND="menu"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -v|--verbose)  VERBOSE=1; shift ;;
      -d|--debug)    DEBUG=1; VERBOSE=1; shift ;;
      -n|--dry-run)  DRY_RUN=1; shift ;;
      -j|--jobs)     PARALLEL_JOBS="$2"; shift 2 ;;
      -s|--source)   SRC_HOST="$2"; shift 2 ;;
      -u|--user)     SRC_USER="$2"; shift 2 ;;
      -p|--port)     SRC_PORT="$2"; shift 2 ;;
      -i|--identity) SSH_KEY="$2"; shift 2 ;;
      -h|--help)     usage; exit 0 ;;
      --version)     echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"; exit 0 ;;
      menu|full|incremental|backup|restore|verify|resume|logs|rollback)
        COMMAND="$1"; shift
        if [[ "${COMMAND}" == "restore" && $# -gt 0 && ! "$1" =~ ^- ]]; then
          RESTORE_PATH="$1"; shift
        fi
        ;;
      *)
        printf 'Unknown argument: %s (use --help)\n' "$1" >&2
        exit 1
        ;;
    esac
  done
}

###############################################################################
# main
###############################################################################
main() {
  # Parse first so --help / --version work without root
  parse_args "$@"
  require_root
  log_init
  check_dependencies
  check_ubuntu
  ssh_build_opts

  log_info "${SCRIPT_NAME} v${SCRIPT_VERSION} starting (cmd=${COMMAND})"

  case "${COMMAND}" in
    menu)        main_menu ;;
    full)
      if [[ -n "${SRC_HOST}" ]] && ! is_local_source; then
        state_set "SRC_HOST" "${SRC_HOST}"
        state_set "SRC_USER" "${SRC_USER}"
        state_set "SRC_PORT" "${SRC_PORT}"
        state_set "SSH_KEY" "${SSH_KEY}"
        test_ssh
        acquire_lock
        state_set "migration_mode" "full"
        state_set "status" "running"
        network_snapshot_dest
        rollback_create
        MIGRATION_ACTIVE=1
        _run_pipeline
        rm -f "${STATE_DIR}/.rollback_pending"
        MIGRATION_ACTIVE=0
        state_set "status" "completed"
        log_success "Full migration completed"
      else
        do_full_migration
      fi
      ;;
    incremental) do_incremental_sync ;;
    backup)      do_backup ;;
    restore)     do_restore "${RESTORE_PATH}" ;;
    verify)      verify_migration ;;
    resume)      do_resume ;;
    logs)        show_logs ;;
    rollback)    rollback_restore ;;
    *)           die "Unknown command: ${COMMAND}" ;;
  esac
}

main "$@"
