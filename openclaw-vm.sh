#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# OpenClaw VM Auto-Provisioning Script for Proxmox VE
#
# Creates an Ubuntu cloud-image VM, installs Node.js (NodeSource) and OpenClaw
# (https://github.com/openclaw/openclaw), and prepares the host so the gateway
# daemon can run as an always-on systemd user service.
#
# Onboarding is deliberately NOT run: no LLM API key is ever handled by this
# script, so no secret can land in the Proxmox host log. The final summary
# prints the exact commands to finish setup over SSH.
#
# Scaffolding (storage/snippet detection, cleanup trap, tee logging, two-tier
# IP detection) is derived from proxmox-bun-vm by Wesley Faulkner:
#   https://github.com/wesley83/proxmox-bun-vm
# Every defensive construct carried over from that script is load-bearing —
# see its git history before "simplifying" any of it.
#
# Version: v1.7.1
# -----------------------------------------------------------------------------
set -euo pipefail

############################################
# Color + UI helpers
############################################
if [ -t 1 ]; then
  RED="$(printf '\033[31m')"
  GREEN="$(printf '\033[32m')"
  YELLOW="$(printf '\033[33m')"
  BLUE="$(printf '\033[34m')"
  CYAN="$(printf '\033[36m')"
  BOLD="$(printf '\033[1m')"
  RESET="$(printf '\033[0m')"
else
  RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; BOLD=""; RESET=""
fi

INFO()  { echo "${BLUE}[INFO]${RESET}  $*"; }
WARN()  { echo "${YELLOW}[WARN]${RESET}  $*"; }
ERROR() { echo "${RED}[ERROR]${RESET} $*" >&2; }
OK()    { echo "${GREEN}[OK]${RESET}    $*"; }
# The || return 0 keeps this errexit-safe: with the && form, any call while
# DEBUG=0 returns 1 and set -e kills the whole script.
DEBUG() { [[ "$DEBUG" -eq 1 ]] || return 0; echo "${CYAN}[DEBUG]${RESET} $*"; }

############################################
# Banner
############################################
SCRIPT_VERSION="v1.7.1"
REPO_URL="https://github.com/openclaw/openclaw"

# %s form rather than putting variables in the format string: harmless today
# (the colour vars hold only escape sequences), but a literal % in any of them
# would corrupt output. Keeps the script shellcheck-clean.
printf '%s%s' "${GREEN}" "${BOLD}"
  cat <<'EOF'
   ___                    ____ _
  / _ \ _ __   ___ _ __  / ___| | __ ___      __
 | | | | '_ \ / _ \ '_ \| |   | |/ _` \ \ /\ / /
 | |_| | |_) |  __/ | | | |___| | (_| |\ V  V /
  \___/| .__/ \___|_| |_|\____|_|\__,_| \_/\_/
       |_|                                    (^)
EOF
printf '%s\n' "${RESET}"

printf '%s           OpenClaw VM Installer for Proxmox VE%s\n' "${CYAN}" "${RESET}"
printf '%s                        %s%s\n' "${GREEN}" "${SCRIPT_VERSION}" "${RESET}"
printf '%s     %s%s\n\n' "${CYAN}" "${REPO_URL}" "${RESET}"

############################################
# Defaults
############################################
# Our own sizing choices, not a published vendor spec. Headroom is for the
# npm global install plus native-module builds, and for later browser
# automation if you add it. NOTE: nothing here downloads a browser —
# openclaw depends on playwright-core, which does NOT fetch Chromium at
# install time, and upstream's install.sh has no browser handling at all.
# Enabling browser automation is a separate step that needs its own
# browser + system libraries. Trim with --memory/--cores/--disk.
MEMORY_MB=8192
CORES=4
DISK_SIZE="40G"
SWAP_SIZE="2G"            # Ubuntu cloud images ship with NO swap; "0" disables

# Floors are hard failures; the "comfortable" values only warn. Sized from
# measured footprint: base rootfs ~2.2G, apt adds ~645M (build-essential's
# toolchain ~400M, cmake+cmake-data ~75M, git 25M), NodeSource nodejs ~120M,
# openclaw's own installed package ~520M as of 2026.9.1 (it roughly doubled
# from 2026.7.1-2 — this number drifts upward, so treat it as a floor), and
# npm/apt caches on top — roughly 5G before the assistant stores anything.
MIN_MEMORY_MB=2048
REC_MEMORY_MB=4096
MIN_DISK_G=8
REC_DISK_G=20
# Free space on the target storage below which we consider it unable to host
# this VM: warn, and (auto-selection only) offer or pick a roomier one. ~5G is
# the measured provisioning footprint; 10 leaves headroom for npm cache + logs.
REC_STORAGE_FREE_G=10
UBUNTU_CODENAME="noble"   # Fallback if LTS auto-detection fails
VM_USER="openclaw"
# Node 24, not 26, deliberately. OpenClaw's own installer sets
# NODE_LINUX_DEFAULT_MAJOR=24 with this rationale: "Linux package repositories
# can publish builds ahead of the Node release line. Provision the supported
# LTS line there so a fresh install never receives a prerelease runtime."
# Still 24 as of OpenClaw 2026.12.1 (NODE_LINUX_DEFAULT_MAJOR=24 in its
# installer), even though Node 26 became LTS in October 2026. NodeSource
# installs the newest patch of the chosen major, which also clears OpenClaw's
# recommended security patch level (24.22.1+ / 26.12.1+). Node 26 remains
# available via --node 26.
NODE_MAJOR=24             # matches OpenClaw installer's Linux default
OPENCLAW_VERSION="latest" # npm version or dist-tag; pin with --openclaw-version
RUNTIME_POLICY="auto"     # auto|node|bun -- see --runtime in the help text
SSH_KEY_PATH="auto"       # auto-detect /root/.ssh/id_ed25519.pub or id_rsa.pub
STORAGE_ID="auto"         # VM disk storage; set via --storage
SNIPPET_STORAGE_ID="auto" # cloud-init snippet storage; set via --snippet-storage
DEBUG=0
_UBUNTU_USER_SET=0        # Set to 1 if --ubuntu is passed on the command line
_NODE_USER_SET=0          # Set to 1 if --node is passed: an explicit major is
                          # never swapped for a different Node already on the image

# Majors this script will install. NodeSource also publishes setup_27.x, but
# Node 27 is pre-release (alpha as of 2026-12) and deliberately not offered.
# 22 and 25 stay accepted for older --openclaw-version pins only: current
# OpenClaw requires 24.16+ or 26.1+, and the capability probe plus the
# post-install check fail loudly if a combination does not work.
SUPPORTED_NODE_MAJORS="22 24 25 26"

############################################
# Resolve latest Ubuntu LTS codename
############################################
# Fetches the current latest active LTS codename from Launchpad's API.
# Falls back to the hard-coded "noble" (24.04 LTS) if python3, curl, or the
# API is unavailable.
#
# Future-proofing note (inherited): when the next .04 enters Active Development
# it is flagged active=true and will be picked here before its cloud image
# exists, causing a loud 404 at the curl step. Pin with --ubuntu to bypass.
get_latest_lts() {
  command -v python3 >/dev/null 2>&1 || return 0
  curl -fsSL --max-time 10 \
    'https://api.launchpad.net/1.0/ubuntu/series?active=true' 2>/dev/null | \
  python3 -c '
import json, sys
data = json.load(sys.stdin)
lts = [s for s in data.get("entries", [])
       if s.get("active", False) and s.get("version", "").endswith(".04")]
if lts:
    def key(s):
        try:
            return tuple(int(p) for p in s["version"].split("."))
        except (ValueError, IndexError):
            return (0,)
    print(max(lts, key=key)["name"])
' 2>/dev/null
}

############################################
# Help menu
############################################
print_help() {
  cat <<EOF
Usage: openclaw-vm.sh [options]

Creates an Ubuntu VM on Proxmox VE with Node.js and OpenClaw installed.
Onboarding is left to you — the summary prints the exact commands.

Options:
  -m, --memory <MB>       RAM in MB (default ${MEMORY_MB}; minimum ${MIN_MEMORY_MB},
                          ${REC_MEMORY_MB}+ recommended)
  -c, --cores <N>         CPU cores (default ${CORES}, must be >= 1)
  -s, --swap <SIZE>       Swap file size with suffix, or 0 to disable
                          (default ${SWAP_SIZE}). Cloud images have no swap.
  -d, --disk <SIZE>       Disk size with suffix (e.g. 40G, 64G; default ${DISK_SIZE}).
                          Must exceed the cloud image's virtual size (~3.5G):
                          qm resize cannot shrink a disk
  -u, --ubuntu <codename> Ubuntu cloud image codename (default: latest active LTS,
                          falls back to noble)
  -n, --node <major>      Node.js major version (default ${NODE_MAJOR};
                          supported: ${SUPPORTED_NODE_MAJORS})
  --openclaw-version <v>  OpenClaw npm version or dist-tag (default
                          ${OPENCLAW_VERSION}; e.g. 2026.9.1, next). Pin it for
                          reproducible builds. Not checked against the registry
                          — a typo only fails once the VM is up
  --runtime <r>           auto, node or bun (default ${RUNTIME_POLICY}). Node is always
                          installed or reused. auto reuses a usable Node already
                          on the image and runs the gateway on Bun only if a Bun
                          that OpenClaw accepts was already there. bun runs the
                          gateway on OpenClaw's pinned Bun fork (verified by
                          checksum). node never uses Bun
  --user <name>           VM username (default: ${VM_USER}; lowercase, must
                          start with letter or _ and be <= 32 chars)
  --storage <id>          Proxmox storage for the VM disk (default: local-lvm
                          if present, else the first active storage with
                          'images' content). Auto-selection skips a storage
                          without room; an explicit value is always honored
  --snippet-storage <id>  Proxmox storage for the cloud-init snippet (default:
                          the first storage with 'snippets' content)
  --ssh-key <path>        SSH public key file (default: auto-detect
                          /root/.ssh/id_ed25519.pub, then id_rsa.pub)
  --debug                 Enable bash debug tracing
  -h, --help              Show help

EOF
}

############################################
# Parse args
############################################
while [[ $# -gt 0 ]]; do
  case "$1" in
    -m|--memory)
      # Leading zeros rejected everywhere: bash (( )) reads them as OCTAL, so
      # '--memory 010000' would pass the floor as 4096 while qm allocates 10000.
      [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || { ERROR "--memory must be a positive integer (MB, no leading zeros)"; exit 1; }
      # A 1 MB VM passed the old '>= 1' check and then failed to boot after the
      # image download and VM creation. Fail here instead.
      (( $2 >= MIN_MEMORY_MB )) || {
        ERROR "--memory ${2} MB is below the ${MIN_MEMORY_MB} MB minimum."
        ERROR "Node plus the npm install of openclaw (8550 files) needs real headroom."
        exit 1
      }
      MEMORY_MB="$2"; shift 2;;
    -c|--cores)
      [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || { ERROR "--cores must be a positive integer (no leading zeros)"; exit 1; }
      CORES="$2"; shift 2;;
    -s|--swap)
      # [1-9] start: '0G' would pass a laxer regex, skip the bare-'0' disable
      # branch, and emit a swap block cloud-init silently ignores.
      [[ "${2:-}" =~ ^([1-9][0-9]*[MGK]|0)$ ]] || {
        ERROR "--swap must be a size with suffix (e.g. 2G, 512M) or exactly 0 to disable"
        exit 1
      }
      SWAP_SIZE="$2"; shift 2;;
    -d|--disk)
      [[ "${2:-}" =~ ^[1-9][0-9]*[MGK]$ ]] || { ERROR "--disk must be a size with suffix and no leading zeros (e.g. 40G) — bare numbers default to MB in qm resize"; exit 1; }
      DISK_SIZE="$2"; shift 2;;
    -u|--ubuntu)
      [[ -n "${2:-}" && "${2:-}" != -* ]] || { ERROR "--ubuntu requires a codename argument"; exit 1; }
      UBUNTU_CODENAME="$2"; _UBUNTU_USER_SET=1; shift 2;;
    -n|--node)
      [[ "${2:-}" =~ ^[0-9]+$ ]] || { ERROR "--node must be a major version number (e.g. 26)"; exit 1; }
      # shellcheck disable=SC2076
      [[ " ${SUPPORTED_NODE_MAJORS} " == *" $2 "* ]] || {
        ERROR "--node ${2}: NodeSource does not publish setup_${2}.x"
        ERROR "Supported majors: ${SUPPORTED_NODE_MAJORS}"
        ERROR "OpenClaw 2026.9.3+ requires Node 24.16+ or 26.1+ (24 is the LTS default)."
        exit 1
      }
      NODE_MAJOR="$2"; _NODE_USER_SET=1; shift 2;;
    --openclaw-version)
      # This value is interpolated into the runcmd YAML and then into a
      # single-quoted argument inside a 'bash -c' string, so this regex — not
      # the quoting — is the injection barrier. The leading-alphanumeric anchor
      # is what blocks '-'/'--' (npm flag injection) and '@'/'/' (package-spec
      # substitution like github:owner/repo). Exact versions and dist-tags
      # pass; ranges like '^2026.9' do not, so pin exactly or use a tag.
      [[ "${2:-}" =~ ^[0-9A-Za-z][0-9A-Za-z._+-]{0,63}$ ]] || {
        ERROR "--openclaw-version must be an npm version or dist-tag (e.g. 2026.9.1, latest, next)"
        exit 1
      }
      OPENCLAW_VERSION="$2"; shift 2;;
    --runtime)
      # Closed set, so the value is safe to interpolate into the runcmd YAML.
      case "${2:-}" in
        auto|node|bun) RUNTIME_POLICY="$2"; shift 2;;
        *) ERROR "--runtime must be one of: auto, node, bun"; exit 1;;
      esac;;
    --user)
      [[ "${2:-}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { ERROR "--user must be a valid Linux username (lowercase, starts with a-z or _, max 32 chars)"; exit 1; }
      VM_USER="$2"; shift 2;;
    --snippet-storage)
      [[ -n "${2:-}" && "${2:-}" != -* ]] || { ERROR "--snippet-storage requires a storage ID argument"; exit 1; }
      SNIPPET_STORAGE_ID="$2"; shift 2;;
    --storage)
      [[ -n "${2:-}" && "${2:-}" != -* ]] || { ERROR "--storage requires a storage ID argument"; exit 1; }
      STORAGE_ID="$2"; shift 2;;
    --ssh-key)
      [[ -f "${2:-}" ]] || { ERROR "--ssh-key: file '${2:-}' not found or not a regular file"; exit 1; }
      [[ "$2" == *.pub ]] || {
        ERROR "--ssh-key: file '$2' does not end in .pub"
        ERROR "HINT: extract the public key from a private key with:"
        ERROR "  ssh-keygen -y -f <private-key> > <name>.pub"
        exit 1
      }
      SSH_KEY_PATH="$2"; shift 2;;
    --debug)     DEBUG=1; shift;;
    -h|--help)   print_help; exit 0;;
    *) ERROR "Unknown option: $1"; exit 1;;
  esac
done

# Auto-detect the latest Ubuntu LTS if the user didn't pin one with --ubuntu
if [[ "$_UBUNTU_USER_SET" -eq 0 ]]; then
  LATEST_LTS="$(get_latest_lts 2>/dev/null || true)"
  if [[ -n "$LATEST_LTS" && "$LATEST_LTS" != "$UBUNTU_CODENAME" ]]; then
    INFO "Auto-detected latest Ubuntu LTS: ${LATEST_LTS} (default was: ${UBUNTU_CODENAME})"
    UBUNTU_CODENAME="$LATEST_LTS"
  fi
fi

[[ "$DEBUG" -eq 1 ]] && set -x

############################################
# Resource sanity (advisory)
############################################
# Hard floors already rejected the impossible; these only warn, because
# overcommit and small VMs are legitimate choices on a homelab node.
(( MEMORY_MB < REC_MEMORY_MB )) && \
  WARN "RAM ${MEMORY_MB} MB is below the recommended ${REC_MEMORY_MB} MB — the npm install may be slow or get OOM-killed."

_disk_num="${DISK_SIZE%[MGK]}"
case "$DISK_SIZE" in
  *G) _disk_g="$_disk_num";;
  *M) _disk_g=$(( _disk_num / 1024 ));;
  *K) _disk_g=$(( _disk_num / 1048576 ));;
  *)  _disk_g=0;;
esac
if (( _disk_g < MIN_DISK_G )); then
  ERROR "--disk ${DISK_SIZE} is below the ${MIN_DISK_G}G minimum."
  ERROR "Base image ~2.2G + build toolchain ~700M + Node ~120M + OpenClaw and"
  ERROR "its caches land near 5G before the assistant stores anything."
  exit 1
fi
(( _disk_g < REC_DISK_G )) && \
  WARN "Disk ${DISK_SIZE} is below the recommended ${REC_DISK_G}G — expect little room for logs, state, and workspace growth."

if HOST_THREADS="$(nproc 2>/dev/null)" && [[ "$HOST_THREADS" =~ ^[0-9]+$ ]]; then
  (( CORES > HOST_THREADS )) && \
    WARN "--cores ${CORES} exceeds this node's ${HOST_THREADS} CPU threads (overcommit; allowed but may hurt other guests)."
fi

# Memory overcommit, the counterpart to the cores check above. Warn-only for the
# same reason: ballooning and overcommit are legitimate on a homelab node. But
# unlike spare CPU threads, memory the host does not have makes `qm start` fail
# outright or pushes the node into swap, so it is worth saying out loud.
HOST_AVAIL_MB="$(awk '/^MemAvailable:/{print int($2/1024); exit}' /proc/meminfo 2>/dev/null)"
if [[ "$HOST_AVAIL_MB" =~ ^[0-9]+$ ]] && (( HOST_AVAIL_MB > 0 )); then
  if (( MEMORY_MB > HOST_AVAIL_MB )); then
    WARN "--memory ${MEMORY_MB} MB exceeds this node's ${HOST_AVAIL_MB} MB currently available."
    WARN "The VM may fail to start or push the node into swap — lower --memory,"
    WARN "or free memory first."
  fi
else
  DEBUG "Could not read MemAvailable; skipping the host memory advisory."
fi

# The cloud image downloads to /tmp on THIS node before it is imported. On a
# typical Proxmox install / is a modest LV while local-lvm takes the rest, so a
# ~700 MB image can fill it. Worth catching here: curl's failure is guarded, but
# it reports "Download failed: <url>", which reads as a network problem and
# sends you debugging the wrong thing. df -Pk is POSIX, 1K blocks, column 4.
IMG_STAGE_DIR="${TMPDIR:-/tmp}"
TMP_AVAIL_KB="$(df -Pk "$IMG_STAGE_DIR" 2>/dev/null | awk 'NR==2{print $4; exit}')"
if [[ "$TMP_AVAIL_KB" =~ ^[0-9]+$ ]] && (( TMP_AVAIL_KB > 0 )); then
  # Cloud images run ~600-800 MB; 2G leaves room for the download plus the
  # qemu-img check that follows it.
  if (( TMP_AVAIL_KB < 2097152 )); then
    WARN "${IMG_STAGE_DIR} has only $(( TMP_AVAIL_KB / 1024 )) MB free; the cloud"
    WARN "image (~700 MB) is staged there before import. If it fills mid-download"
    WARN "the error looks like a network failure, not a full disk."
    WARN "Free space, or re-run with TMPDIR=/path/to/roomier."
  fi
  # Debian 13 (PVE 9) supports a RAM-backed tmpfs /tmp, sized from host RAM.
  # The image is deleted right after import, but until then it is held in
  # memory. /var/tmp is disk-backed on Debian, so it is the easy alternative.
  if [[ "$(stat -f -c %T "$IMG_STAGE_DIR" 2>/dev/null || true)" == "tmpfs" ]]; then
    INFO "${IMG_STAGE_DIR} is a RAM-backed tmpfs; the image (~700 MB) is held in host"
    INFO "memory until it is imported. To stage it on disk: TMPDIR=/var/tmp"
  fi
else
  DEBUG "Could not read free space for ${IMG_STAGE_DIR}; skipping the advisory."
fi

############################################
# Environment validation
############################################
if [[ "$(id -u)" -ne 0 ]]; then
  ERROR "This script must be run as root on a Proxmox VE node."
  exit 1
fi

for cmd in qm pvesh pvesm awk curl ip qemu-img; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    ERROR "Required command '$cmd' not found. Are you running this on a Proxmox node?"
    exit 1
  fi
done

# Host architecture. PVE 9.2 added arm64 hosts, and an arm64 VM differs from
# an x86 one in four ways this script cares about (checked against the
# qemu-server source and the qm chapter of the PVE 9.3 docs):
#   - the guest image must be the arm64 build;
#   - q35 is an x86 chipset; arm64 guests use the 'virt' machine (qm's default);
#   - SeaBIOS is x86-only; arm64 guests boot through UEFI (OVMF/AAVMF), which
#     wants an EFI vars disk or it boots from a throwaway one each start;
#   - 'virt' has no IDE controller, so the cloud-init drive cannot go on ide2
#     (qm would emit bus=ide.N and QEMU would refuse to start the VM).
# x86 keeps exactly the layout that has been tested on real hardware.
HOST_ARCH="$(uname -m 2>/dev/null || true)"
case "$HOST_ARCH" in
  x86_64|amd64) HOST_ARCH="x86_64"; IMG_ARCH="amd64"; CI_DRIVE="ide2" ;;
  aarch64|arm64) HOST_ARCH="aarch64"; IMG_ARCH="arm64"; CI_DRIVE="scsi1" ;;
  *)
    ERROR "Unsupported host architecture '${HOST_ARCH:-unknown}'."
    ERROR "Proxmox VE runs on x86_64 and (since 9.2) arm64; this script supports both."
    exit 1
    ;;
esac

############################################
# VM ID and log setup
############################################
if ! VM_ID="$(pvesh get /cluster/nextid 2>/dev/null)"; then
  ERROR "Failed to get next VM ID — cluster/quorum may be degraded."
  exit 1
fi

VM_NAME="openclaw-${VM_ID}"
LOG_FILE="/var/log/openclaw-vm-${VM_ID}.log"

# Begin logging. The log carries the console password (summary line), so give
# it the same 0600 treatment as the cloud-init snippet — tee would otherwise
# create it 0644 under root's umask. touch+chmod rather than install: a re-run
# appends to an existing log, and this also tightens logs from older versions.
touch "$LOG_FILE"
chmod 600 "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1
TEE_PID=$!

INFO "Log file: $LOG_FILE"
INFO "Script version: $SCRIPT_VERSION"
# One line of context for bug reports. pveversion (no -v) prints a single
# line; '|| true' inside the substitution so a missing or failing pveversion
# cannot abort the script under set -e.
PVE_VERSION_LINE="$(pveversion 2>/dev/null || true)"
INFO "Proxmox: ${PVE_VERSION_LINE:-unknown} (${HOST_ARCH})"
INFO "Using VMID: $VM_ID"
INFO "VM Name: $VM_NAME"
INFO "Ubuntu codename: $UBUNTU_CODENAME"
INFO "Node.js major: $NODE_MAJOR"
INFO "OpenClaw version: $OPENCLAW_VERSION"
INFO "Runtime policy: $RUNTIME_POLICY"
INFO "VM user: $VM_USER"
INFO "Resources: ${MEMORY_MB} MB RAM, ${CORES} cores, disk ${DISK_SIZE}, swap ${SWAP_SIZE}"

############################################
# Cleanup handler
############################################
VM_CREATED=0
KEEP_VM=0   # Set to 1 once the VM is worth keeping: lets the script exit
            # non-zero (so scripted callers see the failure) WITHOUT the trap
            # destroying the VM the operator was promised for inspection.
IMG_FILE=""

cleanup() {
  local exit_code=$?
  if [[ $exit_code -ne 0 ]]; then
    if [[ $VM_CREATED -eq 1 && $KEEP_VM -eq 0 ]]; then
      ERROR "Script failed with exit code $exit_code."
      WARN "Cleaning up VM ${VM_ID}..."
      qm stop "${VM_ID}" >/dev/null 2>&1 || true
      # Report what actually happened: a locked config (e.g. killed mid-
      # importdisk) makes destroy fail, and claiming success would leave an
      # orphan VM with no cue to remove it.
      if qm destroy "${VM_ID}" --purge >/dev/null 2>&1; then
        OK "Destroyed VM ${VM_ID}."
      else
        WARN "Could not destroy VM ${VM_ID} (config locked?). Remove it manually:"
        WARN "  qm stop ${VM_ID}; qm destroy ${VM_ID} --purge"
      fi
      ERROR "See log file for details: ${LOG_FILE}"
    elif [[ $VM_CREATED -eq 1 ]]; then
      WARN "Exit code ${exit_code}: VM ${VM_ID} was KEPT for inspection (not destroyed)."
      WARN "Log file: ${LOG_FILE}"
    else
      ERROR "Script failed with exit code $exit_code."
      ERROR "See log file for details: ${LOG_FILE}"
    fi

    if [[ -n "$IMG_FILE" && -f "$IMG_FILE" ]]; then
      WARN "Removing downloaded image ${IMG_FILE}..."
      rm -f "${IMG_FILE}" || true
    fi
  fi

  # Close stdout to signal EOF to tee (otherwise wait deadlocks — tee blocks
  # on read() of the still-open pipe), then wait for tee to finish flushing.
  exec >/dev/null 2>&1
  wait "${TEE_PID:-}" 2>/dev/null || true

  # Normalize the status to the documented contract (0/1/2, plus the signal
  # codes). Several qm calls are intentionally unguarded, and under set -e they
  # otherwise propagate the TOOL's status — a full thin pool makes
  # `qm importdisk` exit 5, which a caller branching on 0/1/2 misreads as an
  # unknown state. 130/143 are deliberate and preserved (128+SIGINT/SIGTERM).
  # Calling exit inside an EXIT trap sets the final status; bash does not
  # re-enter the trap.
  case $exit_code in
    0|2|130|143) exit "$exit_code" ;;
    *)
      if [[ $VM_CREATED -eq 1 && $KEEP_VM -eq 1 ]]; then
        exit 2
      fi
      exit 1
      ;;
  esac
}
# cleanup hangs off EXIT only. Signals must EXIT THROUGH it, not run it
# directly: a signal trap that merely returns lets bash RESUME the script —
# Ctrl-C during the 17-minute wait would destroy the VM, silence all output
# (cleanup closes stdout and reaps tee), then keep polling the destroyed VM
# and finally exit 2 claiming it was "kept for inspection". Reproduced; the
# split-trap form terminates exactly once with the real exit code.
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

############################################
# Detect VM disk storage
############################################
INFO "Detecting VM disk storage..."

# pvesm status columns: Name(1) Type(2) Status(3) Total(4) Used(5) Available(6) %(7).
# Stable across PVE 6/7/8/9. Note: grep -q here would SIGPIPE the producer and
# fail the pipeline under pipefail — that bug silently broke local-lvm
# selection once already. Keep the redirect form.
if [[ "$STORAGE_ID" != "auto" && -n "$STORAGE_ID" ]]; then
  STORAGE="$STORAGE_ID"
  INFO "Using user-selected storage: ${STORAGE}"
  # storage.cfg is cluster-wide and static — a disabled, unmounted, or
  # other-node storage still shows 'content images' there and would only fail
  # at qm importdisk, AFTER the download and VM creation. Check live state now.
  if ! pvesm status --content images | \
       awk -v s="$STORAGE" 'NR>1 && $1==s && $3=="active"{found=1} END{exit !found}'; then
    ERROR "Storage '${STORAGE}' is not an active images-capable storage on THIS node."
    ERROR "Check 'pvesm status --content images', or omit --storage for auto-detection."
    exit 1
  fi
elif pvesm status | awk 'NR>1{print $1,$3}' | grep '^local-lvm active' >/dev/null; then
  STORAGE="local-lvm"
else
  # --content images matters: on ZFS-root/Ceph nodes the alphabetically-first
  # active storage is 'local' (dir; iso/vztmpl/backup only), which cannot hold
  # VM disks — an unfiltered fallback picks it and dies at the gate below even
  # though an images-capable storage (e.g. local-zfs) sits right next to it.
  STORAGE="$(pvesm status --content images | awk 'NR>1 && $3=="active"{print $1;exit}' || true)"
fi

if [[ -z "${STORAGE}" ]]; then
  ERROR "Could not determine active storage for VM disks."
  exit 1
fi

# Available space (KiB) for one active, images-capable storage. Empty if the
# storage is absent/inactive or the column is unparseable — every caller treats
# empty as "unknown" and degrades rather than guessing.
storage_free_kib() {
  pvesm status --content images 2>/dev/null | \
    awk -v s="$1" 'NR>1 && $1==s && $3=="active" && $6 ~ /^[0-9]+$/ {print $6; exit}'
}

# Active images-capable storages with room, roomiest first: "<name> <KiB>".
storages_with_room() {
  pvesm status --content images 2>/dev/null | \
    awk -v min="$(( REC_STORAGE_FREE_G * 1024 * 1024 ))" \
      'NR>1 && $3=="active" && $6 ~ /^[0-9]+$/ && $6 >= min {print $1, $6}' | \
    sort -k2,2nr
}

# Capacity-aware selection. ONLY for auto-selection: an explicit --storage is
# the operator's decision and is never second-guessed, only warned about.
#
# Auto-selection is otherwise capacity-blind — it prefers local-lvm whenever
# that is active, with no regard for whether anything fits. A full thin pool is
# "active", so the script would pick it, download ~700 MB, create the VM, and
# only then fail at qm importdisk. Observed on real hardware.
if [[ "$STORAGE_ID" == "auto" || -z "$STORAGE_ID" ]]; then
  _cur_kib="$(storage_free_kib "$STORAGE")"
  if [[ "$_cur_kib" =~ ^[0-9]+$ ]] && \
     (( _cur_kib < REC_STORAGE_FREE_G * 1024 * 1024 )); then
    _cur_g=$(( _cur_kib / 1024 / 1024 ))
    _alts="$(storages_with_room | awk -v skip="$STORAGE" '$1!=skip')"

    if [[ -n "$_alts" ]]; then
      WARN "Auto-selected storage '${STORAGE}' has only ${_cur_g}G available;"
      WARN "provisioning wants ~${REC_STORAGE_FREE_G}G."

      if [[ -t 0 ]]; then
        # A terminal is attached, so ask rather than guess: putting VM data on
        # an external or unexpected storage is exactly the kind of choice that
        # should not happen silently. Reachable from the documented one-liner —
        # bash -c "$(curl ...)" passes the script as an ARGUMENT, leaving stdin
        # free (unlike curl | bash, where the script IS stdin).
        echo
        echo "Storages on this node with room for the VM disk:"
        _n=0
        while read -r _sname _skib; do
          [[ -n "$_sname" ]] || continue
          _n=$(( _n + 1 ))
          # Right-align the size so the numbers form a readable column: this is
          # the one screen where the operator is comparing values to decide.
          printf '  %d) %-20s %6sG available\n' \
            "$_n" "$_sname" "$(( _skib / 1024 / 1024 ))"
        done <<< "$_alts"
        printf '  0) %-20s %6sG (keep the original)\n' "$STORAGE" "$_cur_g"
        echo
        echo "Choose 0-${_n}, or press Enter to keep '${STORAGE}':"
        # 0 is accepted explicitly rather than relying on the catch-all below,
        # so the menu does not advertise an option the prompt ignores.
        # Anything else — blank, out of range, non-numeric, EOF — also keeps the
        # original: a stray keystroke must never relocate a VM.
        if read -r _reply && [[ "$_reply" =~ ^[0-9]+$ ]] && \
           (( _reply >= 1 && _reply <= _n )); then
          STORAGE="$(printf '%s\n' "$_alts" | awk -v i="$_reply" 'NR==i{print $1}')"
          OK "Using storage: ${STORAGE}"
        else
          WARN "Keeping '${STORAGE}'. If the import fails for space, re-run with"
          WARN "--storage <id> to choose a different one."
        fi
      else
        # Nobody to ask. Switch to the roomiest storage that fits, and say so
        # loudly — silence here would place VM data somewhere unexpected with
        # no record of why.
        _best="$(printf '%s\n' "$_alts" | awk 'NR==1{print $1}')"
        _best_g="$(printf '%s\n' "$_alts" | awk 'NR==1{print int($2/1024/1024)}')"
        if [[ -n "$_best" ]]; then
          WARN "No terminal attached; auto-switching to '${_best}' (${_best_g}G available)."
          WARN "To force the original despite the space warning, re-run with"
          WARN "  --storage ${STORAGE}"
          STORAGE="$_best"
        fi
      fi
    else
      WARN "Storage '${STORAGE}' has only ${_cur_g}G available and no other"
      WARN "storage on this node has ${REC_STORAGE_FREE_G}G free either."
    fi
  fi
fi

STORAGE_CONTENT="$(
  awk -v target="${STORAGE}" '
    /^[a-z0-9_-]+:/{split($0,a,"[ :]+"); id=a[2]; inblock=(id==target)}
    inblock && $1=="content"{print; exit}
  ' /etc/pve/storage.cfg
)"
# qm importdisk needs the 'images' content type specifically. 'rootdir' is
# container-only (LXC) — a rootdir-only storage would pass a looser gate here
# and then fail at import time, after the VM already exists.
if [[ "$STORAGE_CONTENT" != *images* ]]; then
  ERROR "Storage '${STORAGE}' does not support VM disk images (content: ${STORAGE_CONTENT:-none})."
  ERROR "Enable 'Disk image' content on this storage, or pick another with --storage <id>."
  exit 1
fi

OK "Using disk storage: ${STORAGE}"

# Free-space advisory. Same motive as the live 'active' check above: without it
# a full storage is only discovered at qm importdisk — AFTER a ~600 MB download
# and VM creation, which then get thrown away. An LVM-thin pool at its data
# threshold fails there with "Cannot create new thin volume".
#
# WARN-only, and deliberately so:
#   - Thin pools are overprovisioned by design, so "available" is a soft number;
#     a 40G volume does not consume 40G up front.
#   - pvesm reports in KiB. If that ever changes, or the row can't be parsed, a
#     hard failure here would block runs that would actually succeed.
# Same fail-soft posture as get_latest_lts(): never block on an advisory.
STORAGE_AVAIL_KIB="$(pvesm status --content images 2>/dev/null | \
  awk -v s="$STORAGE" 'NR>1 && $1==s && $3=="active" {print $6; exit}')"
if [[ "$STORAGE_AVAIL_KIB" =~ ^[0-9]+$ ]] && [[ "$STORAGE_AVAIL_KIB" -gt 0 ]]; then
  STORAGE_AVAIL_G=$(( STORAGE_AVAIL_KIB / 1024 / 1024 ))
  # ~5G is the measured floor for image + apt + Node + OpenClaw; 10G leaves room
  # for the npm cache and logs before the assistant stores anything.
  if [[ "$STORAGE_AVAIL_G" -lt 10 ]]; then
    WARN "Storage '${STORAGE}' reports only ${STORAGE_AVAIL_G}G available;"
    WARN "provisioning writes ~5G and wants ~${REC_STORAGE_FREE_G}G of headroom."
    WARN "Free space, or re-run with --storage <id>. To see what is using it:"
    WARN "  pvesm status --content images"
    if [[ "$STORAGE_AVAIL_G" -lt 4 ]]; then
      WARN "  lvs -o lv_name,lv_size,data_percent,metadata_percent   # LVM-thin"
    fi
  else
    DEBUG "Storage ${STORAGE} available: ${STORAGE_AVAIL_G}G"
  fi
else
  DEBUG "Could not read available space for ${STORAGE}; skipping the advisory."
fi

############################################
# Snippet auto-detect
############################################
CFG="/etc/pve/storage.cfg"

if [[ ! -f "${CFG}" ]]; then
  ERROR "Missing storage.cfg — this node may not be healthy."
  exit 1
fi

# All three storage.cfg awks below flush block state on the NEXT header line
# as well as on blank lines and END: PVE's SectionConfig parser accepts files
# with no blank line between blocks (hand-edited/concatenated), and an awk
# that only flushes on NF==0 silently drops such a block's snippets flag.
INFO "Scanning for snippet-capable storages..."
awk '
  function flush() { if(inblock && has) print "  " hdr "\n    (content includes snippets)" }
  /^[a-z0-9_-]+:/ {flush(); hdr=$0; inblock=1; has=0}
  inblock && $1=="content" && /snippets/ {has=1}
  NF==0 {flush(); inblock=0}
  END {flush()}
' "$CFG"

if [[ "$SNIPPET_STORAGE_ID" == "auto" || -z "$SNIPPET_STORAGE_ID" ]]; then
  INFO "Auto-selecting first snippet-enabled storage..."

  SNIPPET_STORAGE_ID="$(
    awk '
      function flush() { if(inblock && has && !printed){ print id; printed=1 } }
      BEGIN{printed=0; inblock=0}
      /^[a-z0-9_-]+:/ {
        flush(); if(printed) exit
        split($0,a,"[ :]+"); id=a[2]
        inblock=1; has=0
      }
      inblock && $1=="content" && /snippets/ {has=1}
      NF==0 {
        flush(); if(printed) exit
        inblock=0
      }
      END { flush() }
    ' "$CFG"
  )"

  SNIPPET_STORAGE_ID="$(printf '%s\n' "$SNIPPET_STORAGE_ID" | head -n1)"

  if [[ -z "$SNIPPET_STORAGE_ID" ]]; then
    ERROR "No storage with 'snippets' content found."
    ERROR "Enable it once via: Datacenter -> Storage -> local -> Edit -> check 'Snippets'"
    exit 1
  fi

  OK "Auto-selected snippet storage: ${SNIPPET_STORAGE_ID}"
else
  INFO "Using user-selected snippet storage: ${SNIPPET_STORAGE_ID}"
fi

HAS_SNIP="$(
  awk -v target="${SNIPPET_STORAGE_ID}" '
    function flush() { if(inblock && has) found=1 }
    /^[a-z0-9_-]+:/{
      flush()
      split($0,a,"[ :]+"); id=a[2]
      inblock=(id==target); has=0
    }
    inblock && $1=="content" && /snippets/ {has=1}
    NF==0 { flush(); inblock=0 }
    END { flush(); if(found) print "yes" }
  ' "$CFG"
)"

if [[ "$HAS_SNIP" != "yes" ]]; then
  ERROR "Storage '${SNIPPET_STORAGE_ID}' does NOT have 'snippets' content."
  exit 1
fi

SNIPPET_BASE_PATH="$(
  awk -v target="${SNIPPET_STORAGE_ID}" '
    /^[a-z0-9_-]+:/{ split($0,a,"[ :]+"); id=a[2]; inblock=(id==target) }
    inblock && $1=="path"{print $2; exit}
  ' "$CFG"
)"

if [[ -z "$SNIPPET_BASE_PATH" ]]; then
  ERROR "Could not determine snippet storage path."
  exit 1
fi

SNIPPET_DIR="${SNIPPET_BASE_PATH}/snippets"
OK "Snippet directory: ${SNIPPET_DIR}"

############################################
# Detect network bridge
############################################
INFO "Detecting network bridge..."

BRIDGE="$(awk '/^auto vmbr/{print $2;exit}' /etc/network/interfaces 2>/dev/null || true)"

if [[ -z "$BRIDGE" ]]; then
  for f in /etc/network/interfaces.d/*; do
    [[ -f "$f" ]] || continue
    candidate="$(awk '/^auto vmbr/{print $2;exit}' "$f" 2>/dev/null || true)"
    if [[ -n "$candidate" ]]; then
      BRIDGE="$candidate"
      break
    fi
  done
fi

if [[ -z "$BRIDGE" && -n "$(ip -o link show vmbr0 2>/dev/null || true)" ]]; then
  BRIDGE="vmbr0"
fi

if [[ -z "$BRIDGE" ]]; then
  ERROR "Could not find network bridge (vmbr)."
  exit 1
fi

OK "Using bridge: ${BRIDGE}"

############################################
# Detect SSH key
############################################
INFO "Detecting SSH key..."

if [[ "$SSH_KEY_PATH" != "auto" && -n "$SSH_KEY_PATH" ]]; then
  SSH_KEY="$SSH_KEY_PATH"
elif [[ -f /root/.ssh/id_ed25519.pub ]]; then
  SSH_KEY="/root/.ssh/id_ed25519.pub"
elif [[ -f /root/.ssh/id_rsa.pub ]]; then
  SSH_KEY="/root/.ssh/id_rsa.pub"
else
  ERROR "No SSH key found. Pass --ssh-key <path>, or create /root/.ssh/id_ed25519.pub."
  exit 1
fi

OK "Using SSH key: $SSH_KEY"

# Keys are embedded as YAML double-quoted strings. Backslashes and double
# quotes are escaped (\ -> \\, " -> \"). $ and ` are safe inside YAML
# double-quoted scalars, and bash expansion here is single-pass.
SSH_KEYS_YAML=""
VALID_KEY_COUNT=0
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line#"${line%%[![:space:]]*}"}"  # trim leading whitespace
  line="${line%"${line##*[![:space:]]}"}"  # trim trailing whitespace
  [[ -z "$line" || "$line" == \#* ]] && continue
  first_token="${line%% *}"
  if [[ "$first_token" =~ ^(ssh-|ecdsa-|sk-) ]]; then
    line_escaped="${line//\\/\\\\}"
    line_escaped="${line_escaped//\"/\\\"}"
    SSH_KEYS_YAML+="      - \"${line_escaped}\""$'\n'
    VALID_KEY_COUNT=$((VALID_KEY_COUNT + 1))
  else
    WARN "Skipping unrecognized line in ${SSH_KEY}: ${line:0:60}..."
  fi
done < "$SSH_KEY"

if [[ $VALID_KEY_COUNT -eq 0 ]]; then
  ERROR "No valid SSH keys found in ${SSH_KEY}."
  ERROR "Expected lines starting with: ssh-rsa, ssh-ed25519, ecdsa-sha2-..., or sk-*"
  exit 1
fi

OK "Loaded ${VALID_KEY_COUNT} SSH key(s) from ${SSH_KEY}"

# Random initial console password; must be changed on first login.
# || true suppresses SIGPIPE (141) from pipefail when head closes the pipe.
RANDOM_PASSWORD="$(LC_ALL=C tr -dc 'A-HJ-Za-km-z0-9' </dev/urandom | head -c 8 || true)"

# Ubuntu cloud images ship with NO swap at all. cloud-init's 'mounts' module
# creates the swapfile during the cloud_init stage — verified to run before
# package_update_upgrade_install and runcmd (cloud_final) — so swap is active
# for the apt and npm install phases, which are the memory spikes.
# A string size is passed through util.human2bytes(), so "2G" is valid.
if [[ "$SWAP_SIZE" == "0" ]]; then
  SWAP_YAML=""
  INFO "Swap: disabled by --swap 0"
else
  SWAP_YAML="swap:
  filename: /swapfile
  size: ${SWAP_SIZE}
"
  INFO "Swap: ${SWAP_SIZE} swapfile at /swapfile"
fi

############################################
# Download Ubuntu cloud image
############################################
IMG_URL="https://cloud-images.ubuntu.com/${UBUNTU_CODENAME}/current/${UBUNTU_CODENAME}-server-cloudimg-${IMG_ARCH}.img"
# Honors TMPDIR so the ~700 MB image can be staged somewhere roomier than / on
# nodes where / is a small LV. Defaults to /tmp, which is the old behavior.
IMG_FILE="$(mktemp "${TMPDIR:-/tmp}/ubuntu-cloudimg-XXXXXX.img")"

INFO "Downloading cloud image:"
INFO "  $IMG_URL"
curl -fsSL "$IMG_URL" -o "$IMG_FILE" || { ERROR "Download failed: $IMG_URL"; rm -f "$IMG_FILE"; exit 1; }

INFO "Verifying image integrity..."
if ! qemu-img check "$IMG_FILE" >/dev/null 2>&1; then
  ERROR "Downloaded image failed integrity check (corrupt or truncated)."
  rm -f "$IMG_FILE"
  exit 1
fi

OK "Image downloaded and verified."

# qm resize with a bare (non-'+') size is ABSOLUTE and shrinking is not
# supported — a --disk at or below the image's virtual size (~3.5G for Ubuntu
# server cloudimg) would fail AFTER the VM exists and get it destroyed by the
# trap. Reject it now, while the only sunk cost is the download.
size_to_bytes() {
  local n="${1%[KMG]}"
  case "$1" in
    *K) echo $((n * 1024));;
    *M) echo $((n * 1024 * 1024));;
    *G) echo $((n * 1024 * 1024 * 1024));;
  esac
}
IMG_VIRT_BYTES="$(
  qemu-img info --output=json "$IMG_FILE" 2>/dev/null | \
    python3 -c 'import json, sys; print(json.load(sys.stdin)["virtual-size"])' 2>/dev/null || true
)"
if [[ -z "$IMG_VIRT_BYTES" ]]; then
  # No python3: parse the human-readable "virtual size: 3.5 GiB (3758096384 bytes)"
  IMG_VIRT_BYTES="$(
    qemu-img info "$IMG_FILE" 2>/dev/null | \
      awk -F'[()]' '/virtual size/{split($2,a," "); print a[1]; exit}' || true
  )"
fi
if [[ "$IMG_VIRT_BYTES" =~ ^[0-9]+$ ]]; then
  REQ_BYTES="$(size_to_bytes "$DISK_SIZE")"
  if (( REQ_BYTES <= IMG_VIRT_BYTES )); then
    ERROR "--disk ${DISK_SIZE} is not larger than the cloud image's virtual size ($((IMG_VIRT_BYTES / 1073741824)) GiB)."
    ERROR "qm resize cannot shrink disks — pass a larger --disk (e.g. 40G)."
    rm -f "$IMG_FILE"
    exit 1
  fi
else
  WARN "Could not determine image virtual size; skipping --disk sanity check."
fi

############################################
# Create VM
############################################
INFO "Creating VM ${VM_ID}..."

# Architecture-specific options; see the HOST_ARCH block for why. --cpu host
# is valid on both (the PVE docs recommend it on supported arm64 hardware).
# The EFI disk lands on the same storage before the import, which is fine:
# the imported disk's volid is read back from unused0 below, never guessed.
if [[ "$HOST_ARCH" == "aarch64" ]]; then
  ARCH_OPTS=(--bios ovmf --efidisk0 "${STORAGE}:1")
else
  ARCH_OPTS=(--machine q35)
fi

qm create "$VM_ID" \
  --name "$VM_NAME" \
  --memory "$MEMORY_MB" \
  --cores "$CORES" \
  --cpu host \
  "${ARCH_OPTS[@]}" \
  --agent enabled=1,fstrim_cloned_disks=1 \
  --net0 "virtio,bridge=${BRIDGE}" \
  --scsihw virtio-scsi-single \
  --serial0 socket \
  --ostype l26 \
  --onboot 1

VM_CREATED=1
OK "VM created."

############################################
# Import disk
############################################
INFO "Importing disk into ${STORAGE}..."

# qm importdisk, NOT qm disk import — the latter is PVE 8+ only. importdisk is
# still a registered alias in the PVE 9.3 qemu-server CLI.
# Guarded so this exits 1 per the documented contract: unguarded, qm's own
# status propagates (a full thin pool exits 5), which scripted callers that
# branch on 0/1/2 would misread.
qm importdisk "$VM_ID" "$IMG_FILE" "$STORAGE" || {
  ERROR "Disk import into '${STORAGE}' failed — see the qm output above."
  ERROR "Most common cause is no free space. An LVM-thin pool at its data"
  ERROR "threshold reports: 'Cannot create new thin volume, free space in thin"
  ERROR "pool ... reached threshold'."
  ERROR "Check free space:  pvesm status --content images"
  ERROR "For LVM-thin also:  lvs -o lv_name,lv_size,data_percent,metadata_percent"
  ERROR "Then free space, or re-run with --storage <id> pointing at another one."
  exit 1
}

# The staged image is no longer needed. Remove it now rather than at exit: the
# script still has the whole guest provisioning wait ahead, and where /tmp is
# a RAM-backed tmpfs (PVE 9 / Debian 13 can be set up that way) the ~700 MB
# would sit in host memory next to the running VM until then.
rm -f "$IMG_FILE" || true
IMG_FILE=""

# Read the actual volid back instead of reconstructing it. On file-based
# storages (dir/NFS/CIFS) importdisk produces '<storage>:<vmid>/vm-<vmid>-disk-0.raw'
# — a guessed '<storage>:vm-<vmid>-disk-0' fails to parse there. And even on
# LVM-thin the index is the lowest FREE one, so a stale orphan volume from an
# earlier failed run would shift the import to disk-1 while the guess silently
# attached the orphan.
DISK_REF="$(qm config "$VM_ID" | awk '/^unused0:/{print $2; exit}')"
if [[ -z "$DISK_REF" ]]; then
  ERROR "Could not locate the imported disk (no unused0 entry in 'qm config ${VM_ID}')."
  exit 1
fi
INFO "Imported disk volid: ${DISK_REF}"
qm set "$VM_ID" --scsi0 "${DISK_REF},iothread=1" --boot order=scsi0

OK "Disk attached."

INFO "Resizing disk to ${DISK_SIZE}..."
qm resize "$VM_ID" scsi0 "$DISK_SIZE"

############################################
# Cloud-init configuration
############################################
INFO "Configuring cloud-init..."

# ide2 on x86 (unchanged, tested), scsi1 on arm64 where 'virt' has no IDE bus.
qm set "$VM_ID" "--${CI_DRIVE}" "${STORAGE}:cloudinit"
qm set "$VM_ID" --ipconfig0 "ip=dhcp"
# --ciuser and --sshkey intentionally omitted: --cicustom user=... below
# provides a full user-data file that REPLACES Proxmox's generated one.

############################################
# Create user-data
############################################
mkdir -p "$SNIPPET_DIR"
USERDATA="${SNIPPET_DIR}/openclaw-${VM_ID}.yaml"

# This file contains the initial console password in plaintext, and PVE
# re-reads it on every boot (--cicustom), so it cannot simply be deleted after
# provisioning. Create it 0600 BEFORE writing: a bare 'cat >' uses root's
# default umask (022), which would leave every VM's password world-readable on
# the node, forever. PVE's daemons read it as root, so 0600 is sufficient.
# NOTE: on NFS snippet storage with root_squash, root cannot read a 0600
# root-owned file — use a storage without root_squash, or relax to 0640 with a
# group PVE can read.
install -m 600 /dev/null "$USERDATA" || {
  ERROR "Could not create user-data snippet at ${USERDATA}"
  exit 1
}

# The user-data is assembled in three parts so the provisioning script can be
# embedded verbatim inside a QUOTED heredoc. That keeps every $ and backtick
# literal and removes an entire class of escaping bugs — the interpolated
# parts stay short and obvious.

# --- Part 1: interpolated (user, keys, password, packages) -------------------
cat > "$USERDATA" <<EOF
#cloud-config
# hostname matters beyond cosmetics: --cicustom REPLACES Proxmox's generated
# user-data (which is where PVE would inject it), so without this the guest
# keeps the image default 'ubuntu' — and that is the name that shows up in
# the router's DHCP leases, colliding across VMs.
hostname: ${VM_NAME}
manage_etc_hosts: true

# name/password are quoted: the --user regex admits 'no', 'off', 'null' etc.,
# which YAML 1.1 would otherwise load as booleans/None and silently attach the
# account and keys to a non-string. The regex forbids '"' and '\', so plain
# double-quoting is always safe.
users:
  - name: "${VM_USER}"
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
${SSH_KEYS_YAML}

# NOTE: expire:true has a far-reaching side effect — until the password is
# changed interactively, PAM refuses EVERY no-TTY SSH command for this user
# ("Password change required but no TTY available."), which is why the host
# polls install status via the QEMU Guest Agent, never SSH.
# 'users:' is the supported form; the old 'list:' form is deprecated since
# cloud-init 22.2 and on the 5-year removal schedule — a trap given this
# script auto-tracks the newest LTS image.
chpasswd:
  expire: true
  users:
    - name: "${VM_USER}"
      password: "${RANDOM_PASSWORD}"
      type: text

${SWAP_YAML}
package_update: true

# Build toolchain mirrors what OpenClaw's own install.sh installs on
# Debian/Ubuntu (install_build_tools_linux):
#   build-essential python3 make g++ cmake
# make/g++/gcc come from build-essential; python3 is already in the cloud
# image (cloud-init needs it) but is listed explicitly so node-gyp's
# requirement is documented rather than assumed.
#
# cmake is the one that is NOT obvious. OpenClaw's main native deps
# (@lydell/node-pty, sqlite-vec) ship per-platform PREBUILT binaries, so the
# happy path compiles nothing — but when a prebuild is missing for the
# running Node ABI/arch, npm falls back to building from source and needs
# cmake. Upstream installs it unconditionally AND greps npm logs for
# "cmake: command not found" / "Failed to build llama.cpp" to install it and
# retry. This script calls npm directly, so it gets neither remedy: without
# cmake pre-installed, that fallback is an unrecoverable provisioning
# failure. ~30 MB to delete an entire failure class.
packages:
  - curl
  - ca-certificates
  - gnupg
  - git
  - unzip
  - openssl
  - build-essential
  - python3
  - cmake
  - qemu-guest-agent
EOF

# --- Part 2: literal (provisioning script) -----------------------------------
cat >> "$USERDATA" <<'YAMLEOF'

write_files:
  # The dpkg-lock timeout must exist BEFORE cloud-init's own packages stage
  # (cloud_config), not just before the provision script (cloud_final) — the
  # 10-package install including qemu-guest-agent races unattended-upgrades
  # too, and losing that race would blind the host's QGA status polling.
  # write_files lands in the cloud_init stage, ahead of both.
  - path: /etc/apt/apt.conf.d/90openclaw-lock-timeout
    permissions: '0644'
    owner: root:root
    content: |
      DPkg::Lock::Timeout "300";
  - path: /usr/local/sbin/openclaw-provision.sh
    permissions: '0755'
    owner: root:root
    content: |
      #!/usr/bin/env bash
      # Installs Node.js + OpenClaw and prepares the gateway to run as an
      # always-on systemd user service. Invoked once by cloud-init runcmd.
      set -euo pipefail

      USAGE="usage: openclaw-provision.sh <user> <node-major> <openclaw-version> <runtime> <node-explicit>"
      VM_USER="${1:?$USAGE}"
      NODE_MAJOR="${2:?$USAGE}"
      OPENCLAW_VERSION="${3:?$USAGE}"
      RUNTIME_POLICY="${4:?$USAGE}"
      NODE_EXPLICIT="${5:?$USAGE}"

      rm -f /var/log/openclaw-install.ok /var/log/openclaw-install.fail

      fail() {
        echo "[FAIL] $*" >&2
        printf '%s\n' "$*" > /var/log/openclaw-install.fail
        exit 1
      }

      # Safety net: fail() only covers guarded commands. If any UNGUARDED
      # command dies under set -e, still write the .fail file — the host
      # polls for .ok/.fail and would otherwise wait out its whole timeout,
      # then point the operator at a status file that does not exist.
      trap 'rc=$?; if [ "$rc" -ne 0 ] && [ ! -f /var/log/openclaw-install.fail ]; then echo "provision script exited ${rc} unexpectedly (see /var/log/openclaw-provision.log)" > /var/log/openclaw-install.fail; fi' EXIT

      # cloud-init does not promise a login-shell environment for runcmd, and
      # runtime detection below has to see /usr/local/bin, where a
      # pre-installed or system-wide runtime normally lives. The Bun
      # installer also reads HOME.
      export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
      export HOME="${HOME:-/root}"

      case "$RUNTIME_POLICY" in
        auto|node|bun) ;;
        *) fail "unknown runtime policy '${RUNTIME_POLICY}' (expected auto, node or bun)" ;;
      esac

      # The dpkg-lock timeout lives in /etc/apt/apt.conf.d/90openclaw-lock-timeout,
      # written by write_files in the cloud_init stage so it covers cloud-init's
      # own packages phase AND the NodeSource setup script's internal apt calls.
      echo "[*] Waiting for any in-flight apt work to finish..."
      apt-get update -qq || true

      # ---- Runtime capability probe ------------------------------------------
      # The single test for "can OpenClaw use this runtime", run against every
      # candidate runtime: an existing Node, the Node we install, an existing
      # Bun, the Bun fork we install. It tests behaviour, not version numbers -- OpenClaw
      # moved its own floor twice inside patch releases (2026.9.2 -> .3 -> .4),
      # so any number hardcoded here goes stale, and floors also conflict with
      # --openclaw-version, where an older pin supports older majors.
      #
      # Lifted from OpenClaw's own installer (node_binary_has_safe_sqlite in
      # install.sh): open node:sqlite, check the SQLite build is
      # WAL-reset-safe, and round-trip embedded NUL bytes through TEXT, BLOB
      # and JSON columns -- the failure runtimes are actually rejected for
      # (nodejs/node#61954 truncates TEXT at the first NUL). Verified to
      # discriminate: Node 24.19 passes, Node 22.23.2 fails with the exact
      # upstream diagnostic. It covers SQLite capability only -- for Bun,
      # OpenClaw also applies its own version rule, checked after install.
      #
      # Only double quotes inside, so it survives this single-quoted
      # assignment within the quoted heredoc. The NUL bytes are built with
      # String.fromCharCode because a literal escape sequence here was once
      # turned into real NUL bytes by an editing tool.
      RUNTIME_PROBE_JS='
      const label = process.versions.bun ? "Bun " + process.versions.bun : "Node " + process.versions.node;
      let DatabaseSync;
      try {
        ({ DatabaseSync } = require("node:sqlite"));
      } catch {
        console.error(label + ": node:sqlite is not available");
        process.exit(1);
      }
      const db = new DatabaseSync(":memory:");
      try {
        const value = db.prepare("SELECT sqlite_version() AS version").get()?.version;
        const match = typeof value === "string" ? /^(\d+)\.(\d+)\.(\d+)$/.exec(value) : null;
        const major = Number(match?.[1]);
        const minor = Number(match?.[2]);
        const patch = Number(match?.[3]);
        const safe =
          major > 3 ||
          (major === 3 &&
            (minor > 51 ||
              (minor === 51 && patch >= 3) ||
              (minor === 50 && patch >= 7) ||
              (minor === 44 && patch >= 6)));
        const text = "a" + String.fromCharCode(0) + "b" + String.fromCharCode(0);
        const bytes = Buffer.from(text, "utf8");
        const json = JSON.stringify({ value: text });
        db.exec("CREATE TABLE probe (text_value TEXT, blob_value BLOB, json_value TEXT)");
        db.prepare("INSERT INTO probe VALUES (?, ?, ?)").run(text, bytes, json);
        const row = db.prepare("SELECT text_value, blob_value, json_value FROM probe").get();
        const textSafe = typeof row?.text_value === "string" && row.text_value.length === text.length && Buffer.from(row.text_value, "utf8").equals(bytes);
        const blobSafe = row?.blob_value instanceof Uint8Array && Buffer.from(row.blob_value).equals(bytes);
        const jsonSafe = row?.json_value === json && JSON.parse(row.json_value).value === text;
        if (!textSafe) {
          console.error(label + ": node:sqlite truncates TEXT at embedded NUL (nodejs/node#61954)");
        } else if (!blobSafe || !jsonSafe) {
          console.error(label + ": node:sqlite NUL round-trip probe failed");
        } else if (!safe) {
          console.error(label + ": SQLite " + value + " is not WAL-reset-safe");
        }
        if (!safe || !textSafe || !blobSafe || !jsonSafe) process.exitCode = 1;
      } finally {
        db.close();
      }
      '
      probe_runtime() {
        "$1" --no-warnings -e "$RUNTIME_PROBE_JS"
      }

      # ---- Node: installed in every mode -------------------------------------
      # Node is installed or reused even under --runtime bun. OpenClaw itself
      # no longer strictly needs it (2026.12.1 supports Bun-only installs via
      # OPENCLAW_PACKAGE_BUN_LAUNCHER and a shell launcher), but this script
      # keeps Node on purpose: it is OpenClaw's default and recommended
      # runtime, the `openclaw` command keeps its Node shebang, and it is what
      # installs OpenClaw here -- including the Bun fork pin read below. Under
      # --runtime bun, Bun runs the gateway service.
      NODE_SOURCE=""
      EXISTING_NODE="$(command -v node 2>/dev/null || true)"
      if [ -n "$EXISTING_NODE" ]; then
        EXISTING_NODE_VER="$("$EXISTING_NODE" -v 2>/dev/null || echo unknown)"
        EXISTING_NODE_MAJOR="${EXISTING_NODE_VER#v}"
        EXISTING_NODE_MAJOR="${EXISTING_NODE_MAJOR%%.*}"
        if [ "$NODE_EXPLICIT" = "1" ] && [ "$EXISTING_NODE_MAJOR" != "$NODE_MAJOR" ]; then
          echo "[*] Found Node ${EXISTING_NODE_VER} at ${EXISTING_NODE}, but --node ${NODE_MAJOR} was requested explicitly."
        elif ! command -v npm >/dev/null 2>&1; then
          echo "[*] Found Node ${EXISTING_NODE_VER} at ${EXISTING_NODE}, but no npm to install OpenClaw with."
        elif probe_runtime "$EXISTING_NODE"; then
          NODE_SOURCE="reused"
          echo "[*] Found Node ${EXISTING_NODE_VER} at ${EXISTING_NODE}; it passes the capability probe -- reusing it."
        else
          echo "[*] Found Node ${EXISTING_NODE_VER} at ${EXISTING_NODE}, but it fails the capability probe (above)."
        fi
      else
        echo "[*] No existing Node found."
      fi

      if [ -z "$NODE_SOURCE" ]; then
        echo "[*] Installing Node.js ${NODE_MAJOR}.x from NodeSource..."
        curl -fsSL -o /tmp/nodesource_setup.sh "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" \
          || fail "could not download NodeSource setup script for Node ${NODE_MAJOR}.x"
        bash /tmp/nodesource_setup.sh || fail "NodeSource setup script failed"
        rm -f /tmp/nodesource_setup.sh
        DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs \
          || fail "apt-get install nodejs failed"
        # NodeSource's setup script exits 0 even when it could not reach its
        # repo (nodesource/distributions#1968, open as of 2026-12). apt then
        # quietly installs Ubuntu's own nodejs instead -- Node 18 on noble,
        # which fails the probe below with a message that blames --node.
        # Both packages install /usr/bin/node, so check that one directly.
        NS_NODE_VER="$(/usr/bin/node -v 2>/dev/null || true)"
        NS_NODE_MAJOR="${NS_NODE_VER#v}"
        NS_NODE_MAJOR="${NS_NODE_MAJOR%%.*}"
        [ "$NS_NODE_MAJOR" = "$NODE_MAJOR" ] \
          || fail "apt installed Node ${NS_NODE_VER:-(none)} instead of NodeSource's ${NODE_MAJOR}.x: the NodeSource repo was not set up, although its setup script reported success. Check that this VM can reach deb.nodesource.com."
        NODE_SOURCE="installed"
      fi

      command -v node >/dev/null 2>&1 || fail "node is not on PATH after install"
      NODE_BIN="$(command -v node)"
      NODE_VER="$(node -v)"
      echo "[*] Node ${NODE_SOURCE}: ${NODE_VER} (${NODE_BIN})"

      # Probe the binary that will actually run, not the one just installed:
      # a failing node earlier on PATH (a tarball in /usr/local/bin, say)
      # shadows NodeSource's /usr/bin/node. Runs BEFORE the OpenClaw install,
      # so a bad runtime fails in seconds instead of after ~520 MB of npm.
      probe_runtime "$NODE_BIN" \
        || fail "Node ${NODE_VER} at ${NODE_BIN} failed OpenClaw's runtime capability probe (see the diagnostic above). Pick a different --node major; if ${NODE_BIN} is not /usr/bin/node, it is shadowing the NodeSource install."

      # ---- Bun: detect only, decide after OpenClaw is installed -----------------
      # A Bun can run the gateway only if OpenClaw itself admits it, and that
      # rule lives in OpenClaw, not here: as of 2026.12.1 it accepts only the
      # latest stable Bun or its own pinned Bun fork, and rejects older stock
      # Bun even when the SQLite probe passes (verified: stock Bun 1.4.2 passes
      # the probe, then OpenClaw refuses it with "requires Bun 1.4.4 or newer").
      # So this block only finds a candidate. The decision waits until the
      # installed OpenClaw can be asked -- see "Gateway runtime" below.
      EXISTING_BUN=""
      if [ "$RUNTIME_POLICY" != "node" ]; then
        EXISTING_BUN="$(command -v bun 2>/dev/null || true)"
        # `|| true`: getent exits 2 for an unknown user, and under pipefail a
        # failing pipeline in an assignment aborts the whole script via set -e.
        BUN_USER_HOME="$(getent passwd "$VM_USER" 2>/dev/null | cut -d: -f6 || true)"
        if [ -z "$EXISTING_BUN" ] && [ -n "$BUN_USER_HOME" ] && [ -x "$BUN_USER_HOME/.bun/bin/bun" ]; then
          EXISTING_BUN="$BUN_USER_HOME/.bun/bin/bun"
        fi
        if [ -n "$EXISTING_BUN" ]; then
          if probe_runtime "$EXISTING_BUN"; then
            echo "[*] Found Bun $("$EXISTING_BUN" --version 2>/dev/null) at ${EXISTING_BUN}; it passes the capability probe."
          else
            echo "[*] Found Bun at ${EXISTING_BUN}, but it fails the capability probe (above)."
            EXISTING_BUN=""
          fi
        fi
      fi

      echo "[*] Installing OpenClaw (${OPENCLAW_VERSION})..."
      npm install -g "openclaw@${OPENCLAW_VERSION}" \
        || fail "npm install -g openclaw@${OPENCLAW_VERSION} failed"

      command -v openclaw >/dev/null 2>&1 || fail "openclaw is not on PATH after npm install"
      # timeout, not just || : a command that HANGS under cloud-init (no TTY)
      # would wedge provisioning forever with no status file ever written.
      # Captured once, stdout+stderr together (never discarded): OpenClaw
      # 2026.9.4 added a "diagnostic exemption" that lets --version print a
      # real version and exit 0 on a Node major it does NOT actually support,
      # as long as that Node is new enough to run the diagnostic path itself
      # (>=22 with node:sqlite). Verified live: on an isolated Node 22 with no
      # other Node reachable to fall back to, `openclaw --version` printed a
      # clean version and exited 0, while `openclaw onboard` genuinely failed
      # ("node:sqlite truncates TEXT at embedded NUL"). A parsed version and a
      # 0 exit code can no longer prove the install is usable on their own --
      # the one thing that still told the truth in that test was OpenClaw
      # writing "Running on an unsupported Node" to stderr even while exiting
      # 0, so both signals are checked below.
      OPENCLAW_VER_RAW="$(timeout 60 openclaw --version 2>&1 || true)"
      # `openclaw --version` prints "OpenClaw <ver> (<hash>)" on its own line;
      # matched explicitly (not just "first line") so stray stderr output
      # ahead of it can never be mistaken for a version. Stripped to the
      # bare "<ver> (<hash>)" so the status file reads "openclaw=2026.9.2
      # (3928bad)" rather than "openclaw=OpenClaw 2026.9.2 (3928bad)", which
      # the host then prints back inside its own parentheses.
      # `|| true` guards against pipefail: grep's own exit status is 1 when
      # nothing matches (the failure case this whole block exists to catch),
      # and under pipefail that propagates to this assignment same as any
      # other failing command -- without the guard, `set -e` would abort the
      # provisioning script right here, silently, with no .fail file ever
      # written and no message at all. Caught by testing the "openclaw
      # produces nothing" case specifically, which the happy-path and
      # exemption-bypass tests alone did not exercise.
      OPENCLAW_VER="$(printf '%s\n' "$OPENCLAW_VER_RAW" \
        | grep -m1 '^OpenClaw ' | sed 's/^OpenClaw[[:space:]]*//' || true)"
      [ -n "$OPENCLAW_VER" ] || OPENCLAW_VER=unknown
      # Second of two layers, and still needed after the capability probe
      # above. The probe tests what the runtime can DO (node:sqlite NUL
      # handling), which is version-agnostic and needs no maintenance. But
      # OpenClaw also rejects runtimes on pure version grounds: its engines
      # field is `>=24.16.0 <25 || >=26.1.0`, so a Node 25 with a perfectly
      # good SQLite build passes the probe and is still refused. Only OpenClaw
      # itself knows that verdict for the version actually installed, which is
      # what this asks it.
      #
      # npm does NOT enforce `engines` on install (engine-strict defaults to
      # false), so `npm install -g` can succeed on a runtime OpenClaw then
      # refuses to run on -- which has bitten a live release: 2026.9.2 -> .3,
      # a PATCH bump, dropped Node 22 and 25 entirely with no install-time
      # warning. Hardcoding either floor here would go stale the same way, so
      # this reads OpenClaw's own answer instead.
      #
      # The "unsupported Node" grep is upstream's exported
      # formatUnsupportedNodeDiagnosticWarning() text -- intentionally
      # user-facing, so more stable to key on than the exemption logic that
      # triggers it (2026.9.4 lets --version exit 0 on an unsupported runtime,
      # which is why exit code alone is not trusted here), but it is still
      # wording, not a contract. If it goes silent after a future release the
      # probe above still covers the capability case, and the next
      # verification pass catches the rest.
      if [ "$OPENCLAW_VER" = "unknown" ] \
        || printf '%s\n' "$OPENCLAW_VER_RAW" | grep -qi "unsupported node"; then
        echo "[*] openclaw --version diagnostic:"
        printf '%s\n' "$OPENCLAW_VER_RAW" | head -5
        fail "openclaw installed but is not usable on Node ${NODE_VER} (openclaw@${OPENCLAW_VERSION}). Try a different --node major, or pin an --openclaw-version known to support this Node."
      fi
      echo "[*] OpenClaw installed: ${OPENCLAW_VER}"

      # OpenClaw 2026.12.1+ warns (on stderr, even for --version) when Node is
      # below its recommended security patch level -- the October 2026 eMudhra
      # compromised-key incident. It is a warning upstream, not an admission
      # failure, so it is surfaced here and in the host summary rather than
      # failing the run. A fresh NodeSource install gets the newest patch and
      # should never trigger it; a reused, older Node can.
      NODE_SECURITY=""
      if printf '%s\n' "$OPENCLAW_VER_RAW" | grep -q "SECURITY WARNING"; then
        NODE_SECURITY="warn"
        echo "[!] $(printf '%s\n' "$OPENCLAW_VER_RAW" | grep -m1 'SECURITY WARNING' || true)"
      fi

      # ---- Gateway runtime: node or bun --------------------------------------
      # auto: Bun only if a usable one was ALREADY present -- "use what is
      #       there" -- so a fresh cloud image (no JS runtime at all) stays on
      #       Node, OpenClaw's primary and recommended runtime.
      # bun:  an admitted existing Bun, otherwise OpenClaw's pinned Bun fork.
      # node: never use Bun.
      OPENCLAW_PKG="$(npm root -g 2>/dev/null || true)/openclaw"
      [ -f "$OPENCLAW_PKG/openclaw.mjs" ] || fail "cannot find the installed OpenClaw package (looked in ${OPENCLAW_PKG})"

      # Ask OpenClaw itself whether it accepts a runtime, using a real command
      # -- --version and a few others are deliberately exempt from its runtime
      # checks, so they prove nothing. `config file` only prints the config
      # path: verified side-effect free against a throwaway state dir, exit 0
      # for an accepted runtime and 1 for a rejected one. This reads
      # OpenClaw's live rule instead of copying a version number that would
      # go stale at its next release.
      openclaw_admits_bun() {
        local t rc=0
        t="$(mktemp -d)"
        OPENCLAW_STATE_DIR="$t/state" OPENCLAW_CONFIG_PATH="$t/openclaw.json" \
          timeout 60 "$1" --no-install "$OPENCLAW_PKG/openclaw.mjs" config file >"$t/out" 2>&1 || rc=$?
        [ "$rc" -eq 0 ] || sed 's/^/    /' "$t/out" | head -6
        rm -rf "$t"
        return "$rc"
      }

      # Install OpenClaw's pinned Bun fork exactly the way OpenClaw's own
      # installer does (stage_bun in install.sh): read the pin that ships
      # INSIDE the OpenClaw package just installed, download that release,
      # check the archive's SHA-256, extract only the pinned entry (never
      # archive-controlled paths), check the binary's SHA-256, and only then
      # run it. The fork is what upstream installs for --runtime bun; stock
      # Bun is supported only while it is the newest stable release, so a
      # stock install would break at the next Bun release, and per OpenClaw's
      # docs only the fork carries the full eMudhra TLS fix.
      install_openclaw_bun_fork() {
        local pin="$OPENCLAW_PKG/scripts/lib/openclaw-bun.json" plat meta work
        [ -f "$pin" ] || fail "this OpenClaw release ships no Bun fork pin (scripts/lib/openclaw-bun.json); re-run with --runtime node."
        case "$(uname -m)" in
          x86_64|amd64) plat=linux-x64 ;;
          aarch64|arm64) plat=linux-arm64 ;;
          *) fail "OpenClaw publishes no Bun fork for $(uname -m); re-run with --runtime node." ;;
        esac
        # Every field is checked against a strict character set before it is
        # used in a URL, a file name, or an unzip entry.
        meta="$(node -e '
          const [pinFile, plat] = process.argv.slice(1);
          const p = JSON.parse(require("fs").readFileSync(pinFile, "utf8"));
          const a = (p.artifacts || {})[plat] || {};
          const f = [p.tag, a.asset, a.sha256, a.executable, a.executableSha256];
          if (f.some((v) => typeof v !== "string" || !/^[A-Za-z0-9._+\/-]+$/.test(v))) process.exit(1);
          console.log(f.join(" "));
        ' "$pin" "$plat" 2>/dev/null || true)"
        [ -n "$meta" ] || fail "could not read a ${plat} entry from the Bun fork pin; re-run with --runtime node."
        # shellcheck disable=SC2086 # fields are validated above: no spaces or glob characters
        set -- $meta
        echo "[*] Installing OpenClaw's pinned Bun fork ($1)..."
        work="$(mktemp -d /tmp/openclaw-bun.XXXXXX)"
        curl -fsSL --retry 3 -o "$work/bun.zip" "https://github.com/openclaw/bun/releases/download/$1/$2" \
          || { rm -rf "$work"; fail "could not download the OpenClaw Bun fork ($1/$2) from github.com"; }
        [ "$(sha256sum "$work/bun.zip" | cut -d' ' -f1)" = "$3" ] \
          || { rm -rf "$work"; fail "Bun fork archive checksum mismatch; nothing was executed."; }
        unzip -p "$work/bun.zip" "$4" > "$work/bun" \
          || { rm -rf "$work"; fail "the Bun fork archive does not contain $4"; }
        [ "$(sha256sum "$work/bun" | cut -d' ' -f1)" = "$5" ] \
          || { rm -rf "$work"; fail "Bun fork executable checksum mismatch; nothing was executed."; }
        # Own directory, linked into /usr/local/bin: /usr/local/bin/bun is one
        # of the fixed places OpenClaw looks for Bun, so it is found from any
        # shell or service. The summary still pins this exact path with
        # --runtime-path, so an older Bun elsewhere can never be picked.
        install -d -m 755 /opt/openclaw-bun/bin
        install -m 755 "$work/bun" /opt/openclaw-bun/bin/bun
        rm -rf "$work"
        ln -sfn /opt/openclaw-bun/bin/bun /usr/local/bin/bun \
          || fail "could not link /usr/local/bin/bun"
        echo "[*] Verified OpenClaw Bun fork $(/opt/openclaw-bun/bin/bun --version 2>/dev/null) (checksums match the pin)."
      }

      GATEWAY_RUNTIME="node"
      BUN_BIN=""
      if [ "$RUNTIME_POLICY" != "node" ]; then
        if [ -n "$EXISTING_BUN" ]; then
          if openclaw_admits_bun "$EXISTING_BUN"; then
            BUN_BIN="$EXISTING_BUN"
            echo "[*] OpenClaw accepts the Bun at ${BUN_BIN}."
          else
            echo "[*] OpenClaw rejects the Bun at ${EXISTING_BUN} (above); not using it."
          fi
        fi
        if [ "$RUNTIME_POLICY" = "bun" ] && [ -z "$BUN_BIN" ]; then
          install_openclaw_bun_fork
          BUN_BIN=/usr/local/bin/bun
          probe_runtime "$BUN_BIN" \
            || fail "the OpenClaw Bun fork failed the runtime capability probe (above); re-run with --runtime node."
          openclaw_admits_bun "$BUN_BIN" \
            || fail "OpenClaw rejected its own pinned Bun fork (above); re-run with --runtime node."
        fi
        if [ -n "$BUN_BIN" ]; then
          GATEWAY_RUNTIME="bun"
        fi
      fi
      echo "[*] Gateway runtime: ${GATEWAY_RUNTIME}${BUN_BIN:+ (${BUN_BIN})} (policy: ${RUNTIME_POLICY})"

      # The gateway runs as a systemd USER service. Without lingering it does
      # not start at boot and is killed when the user's last session exits —
      # the classic "worked when I was SSH'd in, dead by morning" failure.
      # The install page never mentions this; the gateway runbook does.
      echo "[*] Enabling systemd lingering for ${VM_USER}..."
      loginctl enable-linger "$VM_USER" || fail "loginctl enable-linger ${VM_USER} failed"

      # Pre-generate a token the operator can hand to onboarding via
      # --gateway-token and find again later. NOTHING reads this file
      # automatically — onboarding mints its own random token if it isn't
      # passed one — so the printed instructions must wire it explicitly.
      # Generated inside the VM and chmod 600 so it never reaches the
      # Proxmox host log.
      # `|| true` on both of these makes the fail() on the next line reachable.
      # Without it, a failing command substitution in an assignment aborts
      # under set -e (pipefail propagates getent's exit 2 through the pipe),
      # so these friendly messages were dead code: provisioning died with only
      # the EXIT trap's generic "exited unexpectedly". Verified both ways.
      USER_HOME="$(getent passwd "$VM_USER" | cut -d: -f6 || true)"
      [ -n "$USER_HOME" ] || fail "could not resolve home directory for ${VM_USER}"
      # Resolve the primary group instead of assuming it matches the username.
      # cloud-init's users: module does create a matching group by default, but
      # no_user_group or a pre-existing account breaks that assumption and
      # 'install -g' would abort provisioning.
      USER_GROUP="$(id -gn "$VM_USER" 2>/dev/null || true)"
      [ -n "$USER_GROUP" ] || fail "could not resolve primary group for ${VM_USER}"

      install -d -m 700 -o "$VM_USER" -g "$USER_GROUP" "$USER_HOME/.openclaw"
      TOKEN_FILE="$USER_HOME/.openclaw/gateway-token"
      if [ ! -s "$TOKEN_FILE" ]; then
        # Create with final ownership/mode FIRST, then write. A bare redirect
        # would create the file 0644 root:root under root's umask and only fix
        # it afterwards; '>' into an existing file preserves owner and mode.
        install -m 600 -o "$VM_USER" -g "$USER_GROUP" /dev/null "$TOKEN_FILE" \
          || fail "could not create gateway token file"
        openssl rand -hex 32 > "$TOKEN_FILE" || fail "could not generate gateway token"
      fi
      chown "$VM_USER:$USER_GROUP" "$TOKEN_FILE"
      chmod 600 "$TOKEN_FILE"

      # Assert the result rather than trusting it: a silent chown failure here
      # would leave the operator unable to read their own gateway token.
      TOKEN_STAT="$(stat -c '%U %a' "$TOKEN_FILE")"
      [ "$TOKEN_STAT" = "$VM_USER 600" ] \
        || fail "gateway token has wrong ownership/mode (got '${TOKEN_STAT}', want '${VM_USER} 600')"
      DIR_STAT="$(stat -c '%U %a' "$USER_HOME/.openclaw")"
      [ "$DIR_STAT" = "$VM_USER 700" ] \
        || fail "~/.openclaw has wrong ownership/mode (got '${DIR_STAT}', want '${VM_USER} 700')"
      echo "[*] Gateway token written to ${TOKEN_FILE} (${VM_USER}, 600)"

      # Freeze cloud-init now that setup has succeeded. Proxmox derives the
      # NoCloud instance-id from a hash of the user-data AND the network
      # settings (qemu-server Cloudinit.pm; Proxmox bug 1739, open), so a later
      # IP/DNS change in the Cloud-Init tab makes the next boot look like a
      # brand-new instance -- and every per-instance module re-runs: chpasswd
      # puts the original console password back (expired), runcmd re-runs this
      # script (reinstalling the OpenClaw version from creation day), and new
      # SSH host keys are generated. With manual_cache_clean, cloud-init trusts
      # its cached instance instead of re-checking the id (cloudinit/cmd/main.py
      # and stages.py, 26.2). Cost, documented in the README: later Cloud-Init
      # tab network changes no longer apply; change networking in the VM.
      # Written last, so a setup that failed part-way still retries normally.
      printf '%s\n' \
        '# Written by openclaw-vm.sh after a successful setup. Stops cloud-init' \
        '# from re-running first-boot setup (password reset, reinstall, new SSH' \
        '# host keys) when Proxmox changes the instance-id. See the README.' \
        'manual_cache_clean: true' > /etc/cloud/cloud.cfg.d/99-openclaw-vm-freeze.cfg \
        || fail "could not write /etc/cloud/cloud.cfg.d/99-openclaw-vm-freeze.cfg"
      echo "[*] cloud-init frozen: Proxmox Cloud-Init changes won't re-run first-boot setup."

      # gateway= is read back by the host to decide whether the onboarding
      # instructions need --daemon-runtime bun. Kept short: this line is
      # printed verbatim in the host summary.
      # bun= carries the exact path the summary pins with --runtime-path;
      # nodesec=warn means OpenClaw flagged Node's security patch level.
      printf 'node=%s openclaw=%s gateway=%s%s%s\n' "$NODE_VER" "$OPENCLAW_VER" "$GATEWAY_RUNTIME" \
        "${BUN_BIN:+ bun=$BUN_BIN}" "${NODE_SECURITY:+ nodesec=$NODE_SECURITY}" > /var/log/openclaw-install.ok
      echo "[*] Provisioning complete."
YAMLEOF

# --- Part 3: interpolated (runcmd) -------------------------------------------
cat >> "$USERDATA" <<EOF

runcmd:
  # Start the guest agent so the host can resolve the VM IP.
  # The package installs but may not auto-start (static preset on newer Ubuntu).
  - [ systemctl, start, qemu-guest-agent ]
  - [ bash, -c, "/usr/local/sbin/openclaw-provision.sh '${VM_USER}' '${NODE_MAJOR}' '${OPENCLAW_VERSION}' '${RUNTIME_POLICY}' '${_NODE_USER_SET}' >/var/log/openclaw-provision.log 2>&1" ]
EOF

qm set "$VM_ID" --cicustom "user=${SNIPPET_STORAGE_ID}:snippets/$(basename "$USERDATA")"

OK "Cloud-init user-data attached."

############################################
# Start the VM
############################################
INFO "Starting VM..."
qm start "$VM_ID"
OK "VM started."

############################################
# Wait for provisioning + detect VM IP
############################################
# Install status is polled through the QEMU Guest Agent, NOT SSH. This is
# load-bearing: chpasswd 'expire: true' makes PAM refuse every no-TTY SSH
# command for ${VM_USER} ("Password change required but no TTY available.")
# until the password is changed interactively — SSH probes would fail for the
# entire window even when provisioning succeeded perfectly. QGA execs run as
# root inside the guest with no sshd/PAM in the path. The VM IP is collected
# opportunistically along the way; it is only needed for the printed
# instructions, never for status detection.

# Run a command inside the guest via QGA. Prints the command's stdout and
# returns its exit code; returns 125 when the agent is unreachable or the
# response is unparseable (e.g. agent not started yet).
qga_exec() {
  local raw
  raw="$(qm guest exec "$VM_ID" -- "$@" 2>/dev/null)" || return 125
  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$raw" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(125)
if not d.get("exited"):
    sys.exit(125)
# Guest-controlled text lands on the host terminal and in the host log.
# Strip control characters (keep \n and \t) so a compromised guest cannot
# inject ANSI/terminal escape sequences through the status channel.
out = d.get("out-data") or ""
out = "".join(c for c in out if c in "\n\t" or (ord(c) >= 32 and ord(c) != 127))
sys.stdout.write(out)
code = d.get("exitcode", d.get("exit-code", 1))
sys.exit(0 if code == 0 else 1)
'
  else
    # No python3: detect success only; out-data is not extracted.
    # Redirect form, not grep -q: -q exits at first match and can SIGPIPE the
    # producer under pipefail (the catalogued local-lvm bug). Unreachable at
    # today's payload sizes, but keep the file's own convention.
    printf '%s' "$raw" | grep -E '"exit-?code"[[:space:]]*:[[:space:]]*0' >/dev/null
  fi
}

VM_MAC="$(
  qm config "$VM_ID" 2>/dev/null | \
    awk '/^net0:/{n=split($0,a,/[=, ]+/); for(i=1;i<=n;i++)if(a[i] ~ /^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$/){print toupper(a[i]);exit}}'
)"
INFO "VM MAC: ${VM_MAC:-unknown}"

detect_ip() {
  local ipa=""
  # Fast path: neighbor table. Two traps fixed here relative to the parent
  # script: (1) neighbor entries live on the L3 device — the BRIDGE — never
  # on the enslaved tap port, so 'dev tapNNNi0' listings are empty by
  # construction; (2) 'ip neigh show dev X' OMITS the 'dev X' tokens from
  # its output, so the MAC is field $3 there, not $5. No MAC → no ARP
  # matching; the first-neighbor guess is gone (it raced the gateway).
  if [[ -n "$VM_MAC" ]]; then
    ipa="$(ip -4 neigh show dev "$BRIDGE" 2>/dev/null | \
      awk -v mac="$VM_MAC" 'tolower($3) == tolower(mac) {print $1; exit}')" || true
    if [[ -z "$ipa" ]]; then
      ipa="$(ip -4 neigh show 2>/dev/null | \
        awk -v mac="$VM_MAC" 'tolower($0) ~ tolower(mac) {print $1; exit}')" || true
    fi
  fi
  # Reliable path: ask the guest agent directly.
  # 'qm guest cmd <vmid> network-get-interfaces' is the portable form; the
  # 'qm guest network-get-interfaces <vmid>' convenience subcommand does not
  # exist on all PVE versions.
  if [[ -z "$ipa" ]] && command -v python3 >/dev/null 2>&1; then
    ipa="$(
      qm guest cmd "$VM_ID" network-get-interfaces 2>/dev/null | \
        python3 -c '
import json, sys
for iface in json.load(sys.stdin):
    if iface.get("name") in ("lo",):
        continue
    for addr in iface.get("ip-addresses", []):
        if addr.get("ip-address-type") == "ipv4":
            print(addr["ip-address"])
            sys.exit(0)
sys.exit(1)
' 2>/dev/null
    )" || true
  fi
  printf '%s' "$ipa"
}

INSTALL_OK=0
INSTALL_STATUS=""
VM_IP=""
IP_GRACE=12   # extra iterations to keep hunting for the IP once status is known

# ~17 min budget (204 x 5s + QGA call overhead). First boot runs a full
# apt update + 10-package install before runcmd even starts, so the guest
# agent routinely takes several minutes to appear — that silence is normal.
INFO "Waiting for provisioning (Node + OpenClaw) — up to ~17 minutes..."
for _ in {1..204}; do
  if [[ -z "$VM_IP" ]]; then
    VM_IP="$(detect_ip)"
    # The QGA branch of detect_ip returns a guest-asserted string that gets
    # embedded into the printed copy-paste ssh command — validate its shape.
    if [[ -n "$VM_IP" && ! "$VM_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
      WARN "Guest reported a malformed IP ($(printf '%q' "$VM_IP")); ignoring it."
      VM_IP=""
    fi
    [[ -n "$VM_IP" ]] && INFO "Detected VM IP: ${VM_IP}"
  fi

  if [[ -z "$INSTALL_STATUS" ]]; then
    if OUT="$(qga_exec cat /var/log/openclaw-install.ok)"; then
      INSTALL_OK=1
      # From this moment the VM is worth keeping no matter how we exit —
      # without this, a Ctrl-C during the summary would destroy a fully
      # provisioned VM (KEEP_VM was previously only set just before exit 2).
      KEEP_VM=1
      INSTALL_STATUS="${OUT:-ok}"
      OK "Provisioning complete: ${INSTALL_STATUS}"
    else
      rc=$?
      # rc 125 = agent not up yet (skip the second call); rc 1 = agent up
      # but no .ok file — check whether provisioning reported failure.
      if [[ $rc -ne 125 ]] && OUT="$(qga_exec cat /var/log/openclaw-install.fail)"; then
        INSTALL_STATUS="failed: ${OUT:-unknown}"
        # Keep the failed VM NOW, not at exit: Ctrl-C during the ~60s IP
        # grace window after this message is the natural operator reaction,
        # and it must not destroy the evidence the summary promises.
        KEEP_VM=1
        ERROR "OpenClaw provisioning FAILED: ${OUT:-see /var/log/openclaw-provision.log in the VM}"
      fi
    fi
  fi

  if [[ -n "$INSTALL_STATUS" ]]; then
    [[ -n "$VM_IP" || $IP_GRACE -le 0 ]] && break
    IP_GRACE=$((IP_GRACE - 1))
  fi
  sleep 5
done

if [[ -z "$INSTALL_STATUS" ]]; then
  # Unconfirmed after the full window: the VM may still be provisioning —
  # keep it from here on so a signal can't destroy it mid-diagnosis.
  KEEP_VM=1
  WARN "Provisioning did not report a result within the wait window."
  WARN "It may still be running (first boot does a full apt update + install)."
  INFO "Diagnostics:"
  INFO "  guest agent: $(qm guest cmd "$VM_ID" ping >/dev/null 2>&1 && echo 'responding' || echo 'not responding yet')"
  INFO "  VM status:   $(qm status "$VM_ID" 2>&1 || true)"
  WARN "Re-check later from this node (no SSH needed):"
  WARN "  qm guest exec ${VM_ID} -- cat /var/log/openclaw-install.ok"
  WARN "  qm guest exec ${VM_ID} -- tail -n 30 /var/log/openclaw-provision.log"
fi
if [[ -z "$VM_IP" ]]; then
  WARN "Could not determine the VM IP automatically."
  WARN "Find it via the VM console ('ip a'), or in your router's DHCP leases"
  WARN "under the hostname '${VM_NAME}'."
fi

############################################
# Cleanup image
############################################
rm -f "$IMG_FILE" || true

############################################
# Summary
############################################
# NOTE: do NOT 'trap - EXIT' here. The cleanup trap flushes the logging tee on
# every path, and only destroys the VM when the exit code is non-zero AND
# KEEP_VM=0. The summary below prints UNCONDITIONALLY — the onboarding
# instructions are the whole point of the script and must never be withheld
# because a status probe came back inconclusive.

SSH_TARGET="${VM_USER}@${VM_IP:-<vm-ip>}"

# Which runtime the gateway should be onboarded onto. The guest records what
# it actually chose (gateway=node|bun) in the status file; trust that when it
# exists, because under --runtime auto only the guest can know whether a
# usable Bun was already on the image. Pattern-match only, never eval: the
# status text comes from inside the VM. Without a confirmed status, fall back
# to what was requested -- auto then prints the Node form, which still works
# (the gateway simply runs on Node).
case "$INSTALL_STATUS" in
  *gateway=bun*)  GATEWAY_RUNTIME="bun" ;;
  *gateway=node*) GATEWAY_RUNTIME="node" ;;
  *) if [[ "$RUNTIME_POLICY" == "bun" ]]; then GATEWAY_RUNTIME="bun"; else GATEWAY_RUNTIME="node"; fi ;;
esac
# The exact Bun the guest chose, pinned in the instructions with
# --runtime-path. Strict character class, again because it comes from the VM;
# the default is where the guest installs OpenClaw's Bun fork.
GATEWAY_BUN_PATH="/usr/local/bin/bun"
if [[ "$INSTALL_STATUS" =~ (^|[[:space:]])bun=(/[A-Za-z0-9._/-]+)([[:space:]]|$) ]]; then
  GATEWAY_BUN_PATH="${BASH_REMATCH[2]}"
fi

echo
echo "=================================================="
echo " OpenClaw VM Created"
echo "--------------------------------------------------"
echo " VMID          : ${VM_ID}"
echo " Name          : ${VM_NAME}"
echo " Storage       : ${STORAGE}"
echo " Snippets      : ${SNIPPET_STORAGE_ID}"
echo " Bridge        : ${BRIDGE}"
echo " Runtime       : ${RUNTIME_POLICY} (requested; Node ${NODE_MAJOR}.x if none usable)"
echo " OpenClaw      : ${OPENCLAW_VERSION} (requested)"
echo " Log file      : ${LOG_FILE}"
[[ -n "${VM_IP}" ]] && echo " VM IP         : ${VM_IP}"
# The bun= path and nodesec= flag are shown in their own places below; drop
# them here so the status line stays readable within 80 columns.
STATUS_SHOWN="$(printf '%s' "$INSTALL_STATUS" | sed -E 's/[[:space:]](bun|nodesec)=[^[:space:]]*//g')"
if [[ "$INSTALL_OK" -eq 1 ]]; then
  echo " Provisioning  : ${GREEN}OK${RESET} (${STATUS_SHOWN})"
elif [[ -n "$INSTALL_STATUS" ]]; then
  echo " Provisioning  : ${RED}FAILED${RESET} (got as far as: ${STATUS_SHOWN})"
else
  echo " Provisioning  : ${YELLOW}UNCONFIRMED${RESET} (may still be running)"
fi
echo " Console login : ${VM_USER} / ${RANDOM_PASSWORD}  (change on first login)"
echo "=================================================="
echo
if [[ "$INSTALL_STATUS" == *nodesec=warn* ]]; then
  echo "${YELLOW}SECURITY${RESET} — OpenClaw reports this VM's Node.js is below its recommended"
  echo "  security patch level (the October 2026 eMudhra compromised-key incident)."
  echo "  It happens when an older Node already on the image was reused instead"
  echo "  of installed. Upgrade that Node, then: openclaw gateway restart"
  echo "  Details: /var/log/openclaw-provision.log inside the VM."
  echo
fi

if [[ "$INSTALL_OK" -ne 1 ]]; then
  echo "${YELLOW}Provisioning was not confirmed.${RESET} The VM is left running so you can"
  echo "look at it. Start here:"
  echo "  qm guest exec ${VM_ID} -- tail -n 30 /var/log/openclaw-provision.log"
  echo "  qm guest exec ${VM_ID} -- cloud-init status --long"
  echo "  qm guest exec ${VM_ID} -- cat /var/log/openclaw-install.fail"
  echo
  echo "Cloud-init may still be running — on a slow node it can finish minutes"
  echo "after this script gives up. Re-check the first command before assuming"
  echo "it failed."
  echo
  echo "${YELLOW}The steps below are the normal next actions, and apply only once${RESET}"
  echo "${YELLOW}provisioning has actually succeeded.${RESET} Confirm that first:"
  echo "  qm guest exec ${VM_ID} -- cat /var/log/openclaw-install.ok"
else
  echo "Node and OpenClaw are installed; onboarding is NOT done yet — finish"
  echo "it on the VM so no credentials ever touch this host's logs."
fi
echo
echo "  1) Log in. First login forces a password change — the console"
echo "     password above is what PAM asks for as the 'current' one."
echo "     Two ways in, both fine:"
echo "       ssh ${SSH_TARGET}"
echo "       Proxmox GUI -> VM ${VM_ID} -> Console"
echo
echo "     SSH needs your key ON the VM, and only the Proxmox node's key"
echo "     was installed — from any other machine it fails with 'Permission"
echo "     denied (publickey)'. Password SSH is disabled, so there is no"
echo "     password prompt to fall back to. The console needs no key at all"
echo "     and always works; steps 2 and 3 are identical either way."
echo
echo "  2) Run onboarding with the pre-generated gateway token. The wizard"
echo "     will ask how to authenticate — paste an API key, or sign in to"
echo "     a subscription (ChatGPT, Copilot, Qwen, and others are supported):"
if [[ "$GATEWAY_RUNTIME" == "bun" ]]; then
  echo "       openclaw onboard --skip-daemon --daemon-runtime bun \\"
  echo "         --gateway-token \"\$(cat ~/.openclaw/gateway-token)\""
  echo "       openclaw gateway install --runtime bun \\"
  echo "         --runtime-path ${GATEWAY_BUN_PATH} --force"
  echo
  echo "     The second command installs the gateway service on this exact Bun,"
  echo "     so updates and doctor keep it. The openclaw command runs on Node."
else
  echo "       openclaw onboard --install-daemon \\"
  echo "         --gateway-token \"\$(cat ~/.openclaw/gateway-token)\""
fi
echo
echo "     Passing the token is what links that file to the gateway config —"
echo "     nothing reads it automatically. OpenClaw 2026.9.1+ applies the flag"
echo "     correctly; older builds silently minted their own token, so the"
echo "     value that counts is always gateway.auth.token in"
echo "     ~/.openclaw/openclaw.json. 'openclaw gateway auth-token --show'"
echo "     prints the live one."
echo
echo "  3) Start it. On a headless box XDG_RUNTIME_DIR must be exported"
echo "     before any systemctl --user call, or it fails to find the bus:"
echo "       export XDG_RUNTIME_DIR=/run/user/\$(id -u)"
echo "       systemctl --user enable --now openclaw-gateway.service"
echo "       openclaw gateway status --require-rpc"
echo
echo "     (systemd lingering is already enabled for ${VM_USER}, so the"
echo "      gateway survives logout and starts at boot.)"
echo
echo "  4) Open the Control UI — NOT http://<vm-ip>:18789, which can never"
echo "     work. The UI mints a browser device identity (WebCrypto), which"
echo "     needs a secure context: HTTPS or localhost. Plain HTTP to a LAN IP"
echo "     is refused however correct your token is."
echo "     Run the tunnel ON THE MACHINE WHOSE BROWSER YOU WILL USE - not"
echo "     here, and not in the Proxmox console. It needs that machine's"
echo "     SSH key on the VM:"
echo "       ssh -N -L 18789:127.0.0.1:18789 ${SSH_TARGET}"
echo "     Leave that running, then browse to http://localhost:18789/"
echo "     If that machine's key is not on the VM yet, add it from a shell"
echo "     here (the console works fine for this):"
echo "       mkdir -p ~/.ssh && chmod 700 ~/.ssh"
echo "       echo '<paste-your-public-key>' >> ~/.ssh/authorized_keys"
echo "     'openclaw dashboard --no-open' prints the URL with the token in it."
echo "     (Tailscale Serve, Cloudflare Tunnel, nginx+TLS: README step 4.)"
echo
echo "  Logs:  journalctl --user -u openclaw-gateway -f"
echo "  Check: openclaw doctor --lint"
echo
echo "${YELLOW}SECURITY${RESET} — the gateway keeps its loopback default: 127.0.0.1 only,"
echo "  with token auth on every connection. Leave it there. Opening 18789 to"
echo "  the LAN will not make a browser work, and OpenClaw's docs are blunt:"
echo "  \"Never expose the Gateway unauthenticated on 0.0.0.0.\""
echo

if [[ "$INSTALL_OK" -eq 1 ]]; then
  exit 0
else
  # Exit 2: the VM exists and is deliberately kept, but provisioning failed
  # or went unconfirmed — scripted callers must not mistake this for success.
  KEEP_VM=1
  exit 2
fi
