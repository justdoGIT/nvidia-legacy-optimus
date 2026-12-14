#!/usr/bin/env bash
#
# Build the NVIDIA 390.157 kernel modules for the running Linux 6.10 - 7.3
# kernel, and optionally install them together with the userspace tools.
#
# Usage:
#   sudo scripts/build-nvidia-390.157-kernel-7.3.sh --build-only [--work-dir DIR]
#   sudo scripts/build-nvidia-390.157-kernel-7.3.sh --install    [--work-dir DIR]
#
# --build-only  verify the patch series, extract the vendor runfile, apply all
#               patches and compile the four kernel modules. Nothing outside the
#               work directory is modified.
# --install     do the same, then run the vendor installer headlessly: no X, no
#               OpenGL files, no DKMS, no nouveau check.
#
# The patch series requires kernels >= 6.10 (follow_pfn, in_hardirq,
# sysfb_primary_display, dma_fence_signal) and is verified against
# patches/B2SUMS before anything is extracted. The script never reboots, never
# edits the bootloader, never edits /etc/modprobe.d and never starts Xorg.
set -Eeuo pipefail
umask 022

declare -r RUN_VERSION='390.157'
declare -r RUN_FILE="NVIDIA-Linux-x86_64-${RUN_VERSION}.run"
declare -r RUN_URL="https://us.download.nvidia.com/XFree86/Linux-x86_64/${RUN_VERSION}/${RUN_FILE}"
declare -r RUN_B2SUM='44b855cd11f3b2f231f9fb90492ae2e67a67ea3ea83c413e7c90956d38c9730a8bd0321281ae03c6afce633d102f5b499aed25622b9bfd31bdd2c98f0717e95b'
declare -r RUN_TREE="NVIDIA-Linux-x86_64-${RUN_VERSION}"

declare -ar MODULES=(nvidia nvidia-modeset nvidia-drm nvidia-uvm)

# Application order is the AUR nvidia-390xx-utils prepare() order. Do not
# reorder: later patches assume the context produced by earlier ones.
declare -ar PATCHES=(
  kernel-4.16+-memory-encryption.patch
  kernel-6.2.patch
  kernel-6.3.patch
  kernel-6.4.patch
  kernel-6.5.patch
  kernel-6.6.patch
  kernel-6.8.patch
  gcc-14.patch
  kernel-6.10.patch
  kernel-6.12.patch
  kernel-6.13.patch
  kernel-6.14.patch
  gcc-15.patch
  kernel-6.15.patch
  kernel-6.17.patch
  kernel-6.19.patch
  kernel-6.18-nv_workqueue_flush.patch
  kernel-7.0.patch
  kernel-7.2.patch
  kernel-7.3.patch
)

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Build NVIDIA 390.157 for the running kernel (Linux 6.10 - 7.3).

Usage:
  build-nvidia-390.157-kernel-7.3.sh --build-only [--work-dir DIR]
  build-nvidia-390.157-kernel-7.3.sh --install    [--work-dir DIR]

Options:
  --build-only    extract, patch and compile only; no system change.
  --install       also run nvidia-installer headlessly (requires root).
  --work-dir DIR  reuse a work directory instead of a new mktemp -d under
                  /var/tmp. A directory that already holds a patched tree is
                  reused as is; one holding an unpatched tree is refused.
  -h, --help      print this help.

Environment:
  Requires the headers of the running kernel:
  /usr/src/kernel-headers-$(uname -r) and /lib/modules/$(uname -r)/build.
EOF
}

parse_args() {
  MODE=''
  WORK_DIR=''
  while (($#)); do
    case "$1" in
      --build-only) MODE='build' ;;
      --install) MODE='install' ;;
      --work-dir)
        shift
        (($#)) || die '--work-dir requires a directory'
        WORK_DIR="$1"
        ;;
      --work-dir=*) WORK_DIR="${1#*=}" ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) die "unknown argument: $1 (try --help)" ;;
    esac
    shift
  done
  [[ -n $MODE ]] || die 'specify exactly one of --build-only or --install'
}

resolve_environment() {
  local major minor
  SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
  REPO_DIR="$(dirname -- "$SCRIPT_DIR")"
  PATCH_DIR="$REPO_DIR/patches"
  B2SUMS="$PATCH_DIR/B2SUMS"
  KREL="$(uname -r)"
  KSRC="/usr/src/kernel-headers-$KREL"
  KBUILD="/lib/modules/$KREL/build"

  major="${KREL%%.*}"
  minor="${KREL#*.}"
  minor="${minor%%.*}"
  KPKG="linux${major}.${minor}-headers"

  [[ -d $PATCH_DIR ]] || die "missing patch directory: $PATCH_DIR"
  [[ -f $KSRC/Makefile ]] || die "no kernel headers at $KSRC (install $KPKG for $KREL)"
  [[ -e $KBUILD ]] || die "missing kernel build symlink $KBUILD (install $KPKG for $KREL)"
}

check_tools() {
  local tool
  local -a missing=()
  for tool in patch b2sum curl make gcc ld tar bzip2; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  ((${#missing[@]} == 0)) || die "missing required tools: ${missing[*]}"
}

verify_patches() {
  local patch_name
  local -a listed ordered
  [[ -f $B2SUMS ]] || die "missing checksum manifest: $B2SUMS"
  for patch_name in "${PATCHES[@]}"; do
    [[ -f "$PATCH_DIR/$patch_name" ]] || die "missing patch: $patch_name"
  done
  mapfile -t listed < <(awk '{ print $2 }' "$B2SUMS" | LC_ALL=C sort)
  mapfile -t ordered < <(printf '%s\n' "${PATCHES[@]}" | LC_ALL=C sort)
  [[ "${listed[*]}" == "${ordered[*]}" ]] ||
    die "$B2SUMS does not list exactly the ${#PATCHES[@]} patches of this series"
  (cd -- "$PATCH_DIR" && b2sum --quiet -c B2SUMS) || die 'patch checksum verification failed'
  log "verified ${#PATCHES[@]} patch checksums from $B2SUMS"
}

prepare_workdir() {
  if [[ -n $WORK_DIR ]]; then
    mkdir -p -- "$WORK_DIR"
  else
    WORK_DIR="$(mktemp -d "/var/tmp/nvidia-${RUN_VERSION}-k${KREL}.XXXXXX")"
  fi
  LOG_DIR="$WORK_DIR/logs"
  mkdir -p -- "$LOG_DIR"
  RUNFILE="$WORK_DIR/$RUN_FILE"
  TREE="$WORK_DIR/$RUN_TREE"
  log "work directory: $WORK_DIR"
  log "log directory:  $LOG_DIR"
}

runfile_ok() {
  local actual
  actual="$(b2sum -- "$1" | cut -d' ' -f1)"
  if [[ $actual == "$RUN_B2SUM" ]]; then
    return 0
  fi
  printf 'b2sum mismatch: %s\nexpected: %s\nactual:   %s\n' \
    "$1" "$RUN_B2SUM" "$actual" >&2
  return 1
}

fetch_runfile() {
  local part="$RUNFILE.part"
  if [[ -f $RUNFILE ]] && runfile_ok "$RUNFILE"; then
    log "reusing verified $RUNFILE"
    return 0
  fi
  rm -f -- "$part"
  log "downloading $RUN_URL"
  curl --fail --location --retry 3 --connect-timeout 20 --output "$part" "$RUN_URL" ||
    die "download failed: $RUN_URL"
  if ! runfile_ok "$part"; then
    rm -f -- "$part"
    die "checksum mismatch for $RUN_FILE; deleted the partial download"
  fi
  mv -- "$part" "$RUNFILE"
  log "downloaded and verified $RUN_FILE"
}

extract_runfile() {
  if [[ -e $TREE ]]; then
    [[ -f $TREE/.series-applied ]] ||
      die "$TREE exists without a .series-applied marker; use a fresh --work-dir"
    log "reusing patched source tree $TREE"
    return 0
  fi
  log "extracting $RUN_FILE"
  (cd -- "$WORK_DIR" && sh "./$RUN_FILE" --extract-only)
  [[ -x $TREE/nvidia-installer ]] || die "extraction did not produce $TREE/nvidia-installer"
  log "extracted to $TREE"
}

apply_patches() {
  local patch_name plog
  plog="$LOG_DIR/patches.log"
  if [[ -f $TREE/.series-applied ]]; then
    log "patches already applied to $TREE"
    return 0
  fi
  : >"$plog"
  for patch_name in "${PATCHES[@]}"; do
    printf '== %s\n' "$patch_name" >>"$plog"
    if ! patch -Np1 --batch -i "$PATCH_DIR/$patch_name" >>"$plog" 2>&1; then
      printf 'error: patch did not apply cleanly: %s\n' "$patch_name" >&2
      printf -- '--- last 40 lines of %s ---\n' "$plog" >&2
      tail -n 40 "$plog" >&2
      die "patch failed: $patch_name (rejects under $TREE)"
    fi
    printf '  applied %s\n' "$patch_name"
  done
  touch -- "$TREE/.series-applied"
  log "applied ${#PATCHES[@]} patches (log: $plog)"
}

build_modules() {
  local module blog
  blog="$LOG_DIR/make.log"
  log "compiling kernel modules for $KREL (log: $blog)"
  if ! nice -n 10 make -C kernel -j2 modules 2>&1 | tee "$blog"; then
    die "kernel module build failed (log: $blog)"
  fi
  for module in "${MODULES[@]}"; do
    [[ -f "kernel/$module.ko" ]] || die "build did not produce kernel/$module.ko (log: $blog)"
  done
  ls -l kernel/*.ko
}

install_driver() {
  local ilog
  ilog="$LOG_DIR/installer.log"
  [[ ${EUID} -eq 0 ]] || die '--install requires root; rerun with sudo'
  log "running nvidia-installer (log: $ilog)"
  if ! MAKEFLAGS=-j2 ./nvidia-installer --silent --no-questions --accept-license \
    --no-x-check --no-nouveau-check --no-opengl-files \
    --kernel-source-path="$KSRC" 2>&1 | tee "$ilog"; then
    die "nvidia-installer failed (log: $ilog, vendor log: /var/log/nvidia-installer.log)"
  fi
  log "nvidia-installer finished"
}

print_next_steps() {
  printf '\nsource tree : %s\npatcher log : %s\nbuild log   : %s\n' \
    "$TREE" "$LOG_DIR/patches.log" "$LOG_DIR/make.log"
  if [[ $MODE == install ]]; then
    printf 'install log : %s\nvendor log  : /var/log/nvidia-installer.log\n' \
      "$LOG_DIR/installer.log"
  fi
  cat <<'EOF'

Verify the result:
  modinfo -F version nvidia
  modinfo -n nvidia
  sudo modprobe nvidia
  lsmod | grep '^nvidia'
  cat /proc/driver/nvidia/version
  nvidia-smi

This script did not reboot, edit the bootloader, edit /etc/modprobe.d or start Xorg.
EOF
}

main() {
  parse_args "$@"
  resolve_environment
  check_tools
  verify_patches
  prepare_workdir
  fetch_runfile
  extract_runfile
  cd -- "$TREE"
  apply_patches
  build_modules
  if [[ $MODE == install ]]; then
    install_driver
  fi
  print_next_steps
}

main "$@"
