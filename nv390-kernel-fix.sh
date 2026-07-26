#!/usr/bin/env bash
#
# nv390-kernel-fix.sh
#
# Makes the legacy NVIDIA 390.157 DKMS driver build on modern kernels on
# Debian/Ubuntu-family systems.
#
# It does two things:
#
#   1. Fetches the kernel compatibility patches from the AUR
#      nvidia-390xx-utils package, rewrites their paths from Arch's tree
#      layout to the Debian one, selects the ones your target kernel needs,
#      and wires them into dkms.conf.
#
#   2. Fixes SPECTRE_V2_RETPOLINE, which is hardcoded to 0 in the driver's
#      Makefile and makes objtool reject the build on any kernel with
#      CONFIG_MITIGATION_RETPOLINE. See README.
#
# The patches are not redistributed here. They are the work of the AUR
# nvidia-390xx-utils maintainers and are fetched at run time.
#
# Usage:
#   sudo ./nv390-kernel-fix.sh                    # dry run, changes nothing
#   sudo ./nv390-kernel-fix.sh --apply
#   sudo ./nv390-kernel-fix.sh --apply -k 6.8.0-136-generic
#   sudo ./nv390-kernel-fix.sh --src ~/nvidia-390xx-utils   # use a local checkout
#   sudo ./nv390-kernel-fix.sh --revert
#
set -uo pipefail

SRC=/usr/src/nvidia-390.157
CONF="$SRC/dkms.conf"
PDIR="$SRC/patches"
MK="$SRC/Makefile"
AUR_URL="https://aur.archlinux.org/nvidia-390xx-utils.git"

APPLY=0; REVERT=0; KVER=""; LOCAL_SRC=""; SKIP62=1

while [ $# -gt 0 ]; do
  case "$1" in
    --apply)  APPLY=1 ;;
    --revert) REVERT=1 ;;
    --with-6.2) SKIP62=0 ;;
    -k)    shift; KVER="${1:-}" ;;
    --src) shift; LOCAL_SRC="${1:-}" ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1"; exit 2 ;;
  esac
  shift
done

info() { echo -e "\033[1m==>\033[0m $*"; }
warn() { echo -e "\033[33mwarn:\033[0m $*"; }
die()  { echo -e "\033[31mERROR:\033[0m $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run with sudo"

# ---------------------------------------------------------------- revert
if [ "$REVERT" -eq 1 ]; then
  BK=$(ls -1d ${SRC}.bak-* 2>/dev/null | sort | tail -1)
  [ -n "$BK" ] || die "no backup found under ${SRC}.bak-*"
  info "restoring $BK -> $SRC"
  rm -rf "$SRC" && cp -a "$BK" "$SRC" || die "restore failed"
  info "done. rebuild with: dkms autoinstall"
  exit 0
fi

[ -d "$SRC" ] || die "$SRC not found - is nvidia-driver-390 installed?"
[ -f "$CONF" ] || die "$CONF not found"
[ -f "$MK" ]   || die "$MK not found"

# ------------------------------------------------------- target kernel
if [ -z "$KVER" ]; then
  KVER=$(ls -1 /lib/modules 2>/dev/null | sort -V | tail -1)
fi
[ -n "$KVER" ] || die "no kernel found under /lib/modules"
[ -d "/lib/modules/$KVER/build" ] || \
  die "headers missing for $KVER  (install linux-headers-$KVER)"

# 6.8.0-136-generic -> 6.8
KSHORT=$(echo "$KVER" | grep -oE '^[0-9]+\.[0-9]+')
info "target kernel: $KVER  (series $KSHORT)"

# ------------------------------------------------------------- sources
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

if [ -n "$LOCAL_SRC" ]; then
  [ -d "$LOCAL_SRC" ] || die "--src '$LOCAL_SRC' is not a directory"
  AURDIR="$LOCAL_SRC"
  info "using local patch source: $AURDIR"
else
  command -v git >/dev/null || die "git not installed (apt install git), or use --src"
  info "fetching patches from AUR"
  git clone --depth 1 -q "$AUR_URL" "$TMP/aur" 2>/dev/null \
    || die "clone failed. Check network, or clone manually and pass --src"
  AURDIR="$TMP/aur"
  info "cloned $(cd "$AURDIR" && git rev-parse --short HEAD)"
fi

ls "$AURDIR"/kernel-*.patch >/dev/null 2>&1 || die "no kernel-*.patch in $AURDIR"

# ------------------------------------------- pick patches for this kernel
NEEDED=()
for f in "$AURDIR"/kernel-*.patch; do
  b=$(basename "$f" .patch)
  v=$(echo "$b" | grep -oE '[0-9]+\.[0-9]+' | head -1)
  [ -n "$v" ] || continue
  # skip 6.2: the Debian packaging already ships buildfix_kernel_6.2.patch
  if [ "$SKIP62" -eq 1 ] && [ "$v" = "6.2" ]; then continue; fi
  # keep patches at or below the target series
  if [ "$(printf '%s\n%s\n' "$v" "$KSHORT" | sort -V | head -1)" = "$v" ]; then
    NEEDED+=("$f")
  fi
done

[ ${#NEEDED[@]} -gt 0 ] || die "no applicable patches found for series $KSHORT"

info "patches needed for $KSHORT:"
for f in "${NEEDED[@]}"; do echo "    $(basename "$f")"; done

for f in "${NEEDED[@]}"; do
  if [ "$(basename "$f")" = "kernel-6.10.patch" ]; then
    echo
    warn "kernel-6.10.patch is NOT version-gated."
    warn "It makes nv_follow_pfn() return -1 when follow_pfn is absent."
    warn "That is a removed code path in os-mlock.c, not just a build fix."
    warn "Harmless on <6.10. On 6.10+ something quietly stops working."
    echo
  fi
done

# ----------------------------------------- rewrite paths for Debian tree
mkdir -p "$TMP/p"
for f in "${NEEDED[@]}"; do
  sed -E 's#^(--- a)/kernel/#\1/#; s#^(\+\+\+ b)/kernel/#\1/#; s#^(diff --git a)/kernel/(\S+) b/kernel/#\1/\2 b/#' \
    "$f" > "$TMP/p/$(basename "$f")"
done

# ------------------------------------------------------------ dry run
echo
info "dry-run against $SRC"
FAIL=0; declare -A ST
for f in "$TMP"/p/*.patch; do
  n=$(basename "$f" .patch)
  if patch -p1 --dry-run -f -s -d "$SRC" -i "$f" >"$TMP/$n.log" 2>&1; then
    ST[$n]="OK"
  elif patch -p1 --dry-run -f -s -R -d "$SRC" -i "$f" >/dev/null 2>&1; then
    ST[$n]="ALREADY-APPLIED"
  else
    ST[$n]="FAILED"; FAIL=1
  fi
  printf '    %-18s %s\n' "$n" "${ST[$n]}"
done

# retpoline check
RETRO_STATE="already 1"
if grep -qE '^\s*SPECTRE_V2_RETPOLINE \?= 0' "$MK"; then
  RETRO_STATE="needs fix (currently 0)"
fi
printf '    %-18s %s\n' "SPECTRE_V2_RETPOLINE" "$RETRO_STATE"

if [ "$FAIL" -eq 1 ]; then
  echo; info "failure detail:"
  for n in "${!ST[@]}"; do
    [ "${ST[$n]}" = "FAILED" ] && { echo "--- $n ---"; cat "$TMP/$n.log"; }
  done
  echo; die "at least one patch does not apply. Nothing changed."
fi

if [ "$APPLY" -eq 0 ]; then
  echo; info "dry run only. Re-run with --apply to commit."
  exit 0
fi

# ------------------------------------------------------------- backup
BK="${SRC}.bak-$(date +%Y%m%d-%H%M%S)"
info "backing up $SRC -> $BK"
cp -a "$SRC" "$BK" || die "backup failed"

# -------------------------------------------------------------- apply
mkdir -p "$PDIR"
IDX=$(grep -oP '^PATCH\[\K[0-9]+' "$CONF" | sort -n | tail -1)
IDX=$(( ${IDX:-(-1)} + 1 ))

for f in "$TMP"/p/*.patch; do
  n=$(basename "$f" .patch)
  [ "${ST[$n]}" = "ALREADY-APPLIED" ] && { info "skip $n (already applied)"; continue; }
  cp "$f" "$PDIR/$n.patch"
  if grep -q "PATCH\[.*\]=\"$n.patch\"" "$CONF"; then
    info "dkms.conf already references $n.patch"
  else
    echo "PATCH[$IDX]=\"$n.patch\"" >> "$CONF"
    info "dkms.conf += PATCH[$IDX]=$n.patch"
    IDX=$((IDX+1))
  fi
done

# ----------------------------------------------------------- retpoline
if grep -qE '^\s*SPECTRE_V2_RETPOLINE \?= 0' "$MK"; then
  sed -i -E 's/^(\s*SPECTRE_V2_RETPOLINE \?= )0/\11/' "$MK"
  info "Makefile: SPECTRE_V2_RETPOLINE 0 -> 1"
  grep -nE 'SPECTRE_V2_RETPOLINE \?=' "$MK" | sed 's/^/    /'
else
  info "SPECTRE_V2_RETPOLINE already non-zero"
fi

# ------------------------------------------------------------ rebuild
info "rebuilding for $KVER"
dkms remove nvidia/390.157 -k "$KVER" >/dev/null 2>&1 || true
if dkms build nvidia/390.157 -k "$KVER"; then
  dkms install nvidia/390.157 -k "$KVER" || die "dkms install failed"
else
  echo; info "build failed. Last 40 lines of make.log:"
  tail -40 /var/lib/dkms/nvidia/390.157/build/make.log 2>/dev/null
  echo; die "revert with: sudo $0 --revert"
fi

echo
info "dkms status:"
dkms status | sed 's/^/    /'
echo
info "Done."
echo "    Keep your old kernel installed - it stays in GRUB under Advanced options."
echo "    Pin the packages so an update doesn't overwrite /usr/src:"
echo "      sudo apt-mark hold nvidia-driver-390 nvidia-dkms-390"
echo
echo "    After reboot:  uname -r && nvidia-smi && glxinfo | grep renderer"
echo "    If X fails:    boot the old kernel, then sudo $0 --revert"
