#!/usr/bin/env bash
# disk-rescue - read old disks exactly once into images with GNU ddrescue,
# then work from the images only. README.md explains the why and the how.
#
# flake.nix packages it (writeShellApplication puts the tools on PATH and
# runs shellcheck at build time). It also runs standalone; the tools then
# have to be on PATH (README.md, "Without Nix").
set -euo pipefail

root=${DISK_RESCUE_ROOT:-/data/rescue}
mnt_root=${DISK_RESCUE_MNT:-/mnt/rescue}

die() { echo "disk-rescue: $*" >&2; exit 1; }
warn() { echo "disk-rescue: warning: $*" >&2; }
info() { echo "disk-rescue: $*"; }

usage() {
  cat >&2 <<'EOF'
usage: disk-rescue check <device>...
       disk-rescue image [--foreground] [--no-direct] [--yes] <device> <name>
       disk-rescue status
       disk-rescue mount <name>
       disk-rescue umount <name>
EOF
  exit 2
}

need() {
  local missing=() c
  for c in "$@"; do command -v "$c" >/dev/null || missing+=("$c"); done
  [ ${#missing[@]} -eq 0 ] || die "missing tools: ${missing[*]} (see README.md)"
}

as_root() { [ "$(id -u)" -eq 0 ] || die "must run as root"; }

check_name() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "invalid name '$1' (a-z, 0-9, - and _)"
}

# The kernel device behind $1, which must be a whole disk: an image of a
# single partition would lose the partition table and everything between.
resolve_disk() {
  local dev
  dev=$(readlink -f "$1")
  [ -b "$dev" ] || die "$1 is not a block device"
  [ "$(lsblk -dno TYPE "$dev")" = disk ] || die "$1 is not a whole disk - pass the disk, not a partition"
  echo "$dev"
}

# A stable name for the record: the disk's /dev/disk/by-id link. A USB-SATA
# adapter that resets comes back as a different /dev/sdX.
by_id() {
  local link
  for link in /dev/disk/by-id/*; do
    case $link in *-part*|*/wwn-*) continue ;; esac
    if [ "$(readlink -f "$link")" = "$1" ]; then echo "$link"; return; fi
  done
  echo "$1"
}

# What identifies a disk across runs. Resuming a name with another disk
# would write that disk's sectors into the first one's image.
fingerprint() {
  echo "$(lsblk -dno MODEL "$1" | xargs)|$(lsblk -dno SERIAL "$1" | xargs)|$(blockdev --getsize64 "$1")"
}

# Refuse anything the system uses: mounted, swap, or with device-mapper,
# LUKS or RAID on top (that is how the host's own disks usually look).
ensure_unused() {
  if lsblk -lnpo TYPE "$1" | grep -qvxE 'disk|part'; then
    die "$1 is in use (device-mapper, LUKS or RAID on it)"
  fi
  if [ -n "$(lsblk -lnpo MOUNTPOINTS "$1" | tr -d '[:space:]')" ]; then
    die "$1 or one of its partitions is mounted or used as swap"
  fi
}

# Read-only in the kernel, for the disk and every partition: nothing - no
# tool, no typo - can write to the original after this. Lasts until the
# disk is unplugged or the host reboots.
set_readonly() {
  lsblk -lnpo NAME "$1" | while read -r d; do blockdev --setro "$d"; done
  [ "$(blockdev --getro "$1")" = 1 ] || die "could not make $1 read-only"
}

# smartctl, retried with the SAT pass-through spelled out: some USB-SATA
# adapters only answer with -d sat. Exit bits 0/1 mean the device could not
# be opened or identified; the other bits report the disk's state and must
# not stop the script.
smart() {
  local out rc=0
  out=$(smartctl "$@" 2>&1) || rc=$?
  if (( rc & 3 )); then out=$(smartctl -d sat "$@" 2>&1) || true; fi
  printf '%s\n' "$out"
}

# btrfs only compresses a file as long as its first ranges compress well; an
# image whose first megabytes don't is then stored uncompressed as a whole.
# The compression property on the directory is inherited by new files and
# keeps btrfs from giving up on them (only the ranges that really don't
# compress stay raw).
compress_dir() {
  [ "$(stat -f -c %T "$1")" = btrfs ] || { warn "$1 is not on btrfs - images are not compressed (--sparse still saves the empty areas)"; return 0; }
  command -v btrfs >/dev/null || { warn "btrfs-progs missing - compression property on $1 not set"; return 0; }
  [ "$(btrfs property get "$1" compression 2>/dev/null)" = compression=zstd ] || btrfs property set "$1" compression zstd
}

cmd_check() {
  [ $# -ge 1 ] || usage
  as_root
  local arg dev attrs
  for arg in "$@"; do
    dev=$(resolve_disk "$arg")
    echo "== $(by_id "$dev")"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MODEL,SERIAL,TRAN "$dev"
    echo "sector size: logical $(blockdev --getss "$dev"), physical $(blockdev --getpbsz "$dev")"
    smart -H "$dev" | grep -iE 'overall-health|health status' \
      || warn "no SMART health status for $dev (adapter without SAT pass-through?)"
    # 5 reallocated, 187 reported uncorrectable, 197 pending, 198 offline
    # uncorrectable: anything but 0 means the disk is failing - image it first.
    attrs=$(smart -A "$dev" | awk '$1 ~ /^(5|187|197|198)$/ { print "  " $1 " " $2 " = " $10 }')
    if [ -n "$attrs" ]; then
      echo "$attrs"
      if echo "$attrs" | awk '$4 != 0 { bad = 1 } END { exit !bad }'; then
        warn "$dev has reallocated, pending or uncorrectable sectors - image this disk first"
      fi
    else
      warn "no SMART attributes for $dev"
    fi
    echo
  done
}

cmd_image() {
  local foreground=0 direct=1 yes=0
  while [ $# -gt 0 ]; do
    case $1 in
      --foreground) foreground=1 ;;
      --no-direct) direct=0 ;;
      --yes) yes=1 ;;
      -*) usage ;;
      *) break ;;
    esac
    shift
  done
  [ $# -eq 2 ] || usage
  as_root
  local dev name dir fp size free answer ts unit
  dev=$(resolve_disk "$1")
  name=$2
  check_name "$name"
  dir=$root/$name
  unit=disk-rescue-$name

  ensure_unused "$dev"
  set_readonly "$dev"
  info "$dev is read-only now"

  fp=$(fingerprint "$dev")
  if [ -e "$dir/info.txt" ]; then
    [ "$(sed -n 's/^fingerprint=//p' "$dir/info.txt")" = "$fp" ] \
      || die "$dir belongs to another disk ($(sed -n 's/^fingerprint=//p' "$dir/info.txt")), this is $fp"
    info "resuming $name"
  else
    mkdir -p "$root"
    compress_dir "$root"
    size=$(blockdev --getsize64 "$dev")
    free=$(df --output=avail -B1 "$root" | tail -n1 | tr -d ' ')
    if [ "$free" -lt "$size" ] && [ $yes -eq 0 ]; then
      warn "$root has $((free / 1000**3)) GB free, the disk is $((size / 1000**3)) GB"
      warn "empty areas and compression usually make the image smaller, but not always"
      read -r -p "continue anyway? [y/N] " answer
      [ "$answer" = y ] || exit 1
    fi
    mkdir -p "$dir"
    compress_dir "$dir"
    {
      echo "name=$name"
      echo "device_id=$(by_id "$dev")"
      echo "fingerprint=$fp"
      echo "model=$(lsblk -dno MODEL "$dev" | xargs)"
      echo "serial=$(lsblk -dno SERIAL "$dev" | xargs)"
      echo "transport=$(lsblk -dno TRAN "$dev" | xargs)"
      echo "size_bytes=$(blockdev --getsize64 "$dev")"
      echo "logical_sector_size=$(blockdev --getss "$dev")"
      echo "physical_sector_size=$(blockdev --getpbsz "$dev")"
      echo "started=$(date -Is)"
    } > "$dir/info.txt"
    sfdisk -d "$dev" > "$dir/partition-table.txt" 2>&1 || true
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,PARTTYPENAME "$dev" > "$dir/lsblk.txt"
    lsblk -lnpo NAME "$dev" | xargs blkid > "$dir/blkid.txt" 2>&1 || true
  fi

  # The SMART state at every start, to see whether the disk got worse.
  ts=$(date +%Y%m%d-%H%M%S)
  smart -x "$dev" > "$dir/smart-$ts.txt"

  # NixOS with system.autoUpgrade.allowReboot: a reboot interrupts the run.
  if systemctl is-active --quiet nixos-upgrade.timer 2>/dev/null; then
    warn "nixos-upgrade.timer is active: an automatic reboot would interrupt the run (it resumes with the same command - README.md)"
  fi

  if [ $foreground -eq 1 ]; then
    cmd_run "$dev" "$name" "$direct"
    return
  fi
  if systemctl is-active --quiet "$unit"; then die "$unit is already running"; fi
  # A transient unit: keeps running when the SSH session drops, output in
  # the journal. PATH is passed on for the standalone case (nix shell).
  systemd-run --unit="$unit" --collect --description="disk-rescue image $name" \
    --setenv=PATH="$PATH" --setenv=DISK_RESCUE_ROOT="$root" \
    "$BASH" "$(readlink -f "$0")" run "$dev" "$name" "$direct"
  info "started $unit - follow it with: journalctl -fu $unit"
}

# The long part, in the unit or in the foreground. Not meant to be called
# directly; `image` does the checks first.
cmd_run() {
  [ $# -eq 3 ] || usage
  local dev=$1 name=$2 direct=$3 dir img map opts
  dir=$root/$name
  img=$dir/$name.img
  map=$dir/$name.map
  exec 9>"$dir/.lock"
  flock -n 9 || die "$name is already being imaged"

  # --sparse: all-zero blocks become holes instead of written zeros.
  # --idirect: bypass the page cache, so a bad sector costs one sector and
  # not a whole cached page; needs the disk's real sector size.
  opts=(--sparse --sector-size="$(blockdev --getss "$dev")")
  [ "$direct" = 1 ] && opts+=(--idirect)

  info "pass 1: everything that reads easily, bad areas are skipped"
  ddrescue "${opts[@]}" --no-scrape "$dev" "$img" "$map"
  info "pass 2: the skipped areas, then 3 retries of what is still bad"
  ddrescue "${opts[@]}" --retry-passes=3 "$dev" "$img" "$map"

  ddrescuelog -t "$map" | tee "$dir/summary.txt"
  if ddrescuelog --done-status "$map"; then
    info "every sector was read"
  else
    warn "some areas could not be read - summary.txt lists how much"
  fi

  info "checksum of the image"
  (cd "$dir" && sha256sum "$name.img" > "$name.img.sha256")
  chmod 0444 "$img"
  echo "finished=$(date -Is)" >> "$dir/info.txt"
  info "$name done: $img"
}

cmd_status() {
  local d name state
  for d in "$root"/*/; do
    [ -e "$d/info.txt" ] || continue
    name=$(basename "$d")
    if ! flock -n "$d/.lock" true; then state=running
    elif grep -q '^finished=' "$d/info.txt"; then state=finished
    else state="stopped, not finished"
    fi
    echo "== $name ($state)"
    if [ -e "$d/$name.map" ]; then ddrescuelog -t "$d/$name.map"; fi
    echo
  done
  df -h "$root" 2>/dev/null || info "nothing in $root yet"
}

cmd_mount() {
  [ $# -eq 1 ] || usage
  as_root
  local name=$1 dir img ss loop part mp fstype parts
  check_name "$name"
  dir=$root/$name
  img=$dir/$name.img
  [ -e "$img" ] || die "no image $img"
  flock -n "$dir/.lock" true || die "$name is still being imaged"
  [ -z "$(losetup -j "$img")" ] || die "$name is already attached - disk-rescue umount $name first"

  # The sector size the disk reported: behind a USB adapter that can be 4096,
  # and the partition table only makes sense with the same size.
  ss=$(sed -n 's/^logical_sector_size=//p' "$dir/info.txt")
  loop=$(losetup --find --show --read-only --partscan --sector-size "${ss:-512}" "$img")
  udevadm settle
  parts=("$loop"p*)
  [ -b "${parts[0]}" ] || parts=("$loop")  # no partition table: the whole image

  for part in "${parts[@]}"; do
    mp=$mnt_root/$name/${part#"$loop"}
    [ "$part" = "$loop" ] && mp=$mnt_root/$name/whole
    fstype=$(blkid -o value -s TYPE "$part" || true)
    mkdir -p "$mp"
    case $fstype in
      ntfs)
        # ntfs3 (kernel) first; ntfs-3g also mounts volumes Windows left
        # hibernated or unclean, read-only.
        mount -t ntfs3 -o ro,nosuid,nodev,noexec "$part" "$mp" 2>/dev/null \
          || { command -v ntfs-3g >/dev/null && ntfs-3g -o ro,nosuid,nodev,noexec "$part" "$mp"; } \
          || { warn "$part (ntfs) could not be mounted"; rmdir "$mp"; continue; }
        ;;
      "")
        warn "$part: no filesystem recognised, skipped"
        rmdir "$mp"
        continue
        ;;
      *)
        mount -o ro,nosuid,nodev,noexec "$part" "$mp" \
          || { warn "$part ($fstype) could not be mounted"; rmdir "$mp"; continue; }
        ;;
    esac
    info "$part ($fstype) -> $mp"
  done
}

cmd_umount() {
  [ $# -eq 1 ] || usage
  as_root
  local name=$1 mp
  check_name "$name"
  for mp in "$mnt_root/$name"/*/; do
    [ -d "$mp" ] || continue
    if mountpoint -q "$mp"; then umount "$mp"; fi
    rmdir "$mp"
  done
  rmdir "$mnt_root/$name" 2>/dev/null || true
  losetup -j "$root/$name/$name.img" | cut -d: -f1 | while read -r loop; do losetup -d "$loop"; done
}

need lsblk blockdev smartctl ddrescue ddrescuelog sfdisk blkid losetup mount mountpoint flock udevadm systemd-run awk sha256sum

case ${1:-} in
  check) shift; cmd_check "$@" ;;
  image) shift; cmd_image "$@" ;;
  run) shift; cmd_run "$@" ;;
  status) shift; cmd_status $1 ;;
  mount) shift; cmd_mount "$@" ;;
  umount) shift; cmd_umount "$@" ;;
  *) usage ;;
esac
