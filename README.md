# disk-rescue

Reads old disks **exactly once** into an image with
[GNU ddrescue](https://www.gnu.org/software/ddrescue/). Everything after
that - copying photos out, looking for deleted files - works on the images,
never on the originals.

Written for a handful of old NTFS disks with several partitions each, read
through a USB-SATA adapter on a Linux host. Nothing in it is NTFS-specific
except the mount fallback; any partition table and filesystem Linux can read
works.

## Why images and not a file copy

- **Old disks may fail.** Every read can make them worse. ddrescue reads the
  healthy areas first, skips bad ones and retries them at the end. A map file
  records the progress, so an interruption only costs time.
- **Deleted files stay recoverable** (`photorec` on the image). A file copy
  loses them.
- **Everything is kept**: all partitions, filesystem metadata, timestamps,
  NTFS alternate data streams. Nothing has to be decided up front.

## What it does to protect the original

- Only whole disks are accepted, nothing that is mounted, used as swap or has
  device-mapper/LUKS/RAID on top (that rules out the host's own disks in
  most setups - still double-check the device).
- The disk and all its partitions are set read-only in the kernel
  (`blockdev --setro`) before anything else. This lasts until the disk is
  unplugged or the host reboots; `image` sets it again on every run.
- A name stays bound to its disk (model, serial, size in `info.txt`):
  resuming a name with another disk is refused.
- The original is never mounted. Mounting happens on the image, read-only.

## Install

**With Nix**, without installing:

```bash
nix run github:tioan/disk-rescue -- check /dev/sdb
```

**On NixOS**, as a flake input:

```nix
{
  inputs.disk-rescue.url = "github:tioan/disk-rescue";
  inputs.disk-rescue.inputs.nixpkgs.follows = "nixpkgs";

  outputs = { nixpkgs, disk-rescue, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      modules = [
        disk-rescue.nixosModules.default
        { programs.disk-rescue.enable = true; }
        # ...
      ];
    };
  };
}
```

This puts `disk-rescue` and `testdisk` (for `photorec`) on the system.

**Without Nix**: the script is plain bash. It needs `ddrescue`,
`smartmontools`, `util-linux`, `coreutils`, `gawk`, `gnused`, `gnugrep` and
`systemd`, optionally `ntfs-3g` and `btrfs-progs`; it names what is missing.

```bash
bash disk-rescue.sh check /dev/sdb
```

The background mode passes the PATH of the shell on to the systemd unit, so
it also works from inside a `nix shell`.

## Space: `--sparse` and compression

Images go to `/data/rescue/<name>/` (`DISK_RESCUE_ROOT` changes that). An
image has the full size of the disk, so two things keep it smaller:

- **`--sparse`**: blocks that contain only zeros are not written; the file
  gets a "hole" there, which takes no space. Areas of the disk that were
  never written are usually zeros.
- **zstd compression on btrfs**: a btrfs mounted with `compress=zstd` stops
  compressing a file as soon as its first parts don't compress well, and
  then stores the whole file uncompressed. The script sets the btrfs
  property `compression=zstd` on the image root and each image directory.
  New files inherit it, and btrfs then keeps trying on every part. Parts
  that really don't compress (JPEGs, ZIPs) stay as they are. On other
  filesystems only `--sparse` applies.

Areas that were once used and then deleted are not zeros: they keep their
old content (and with it the deleted files) and take space like any other
data. `image` warns before it starts if the free space is less than the
disk size, and `disk-rescue status` shows the space left. If it runs full,
ddrescue stops; free space and run the same command again.

## Workflow

All commands as root.

### 1. Plug in and check all disks

```bash
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN
```

```bash
disk-rescue check /dev/sdb /dev/sdc
```

`check` shows model, serial, size, sector size, partitions, the SMART health
and the four attributes that matter (5, 187, 197, 198). Anything but 0 there
is a warning: **image the worst disk first**.

### 2. Image a disk

Use the `/dev/disk/by-id/...` path from `check` if possible: if the USB
adapter resets, the disk can come back as a different `/dev/sdX`. The name
is free (`a-z`, `0-9`, `-`, `_`), e.g. `disk1-wd-1tb`.

**Default: in the background, as a systemd unit**

```bash
disk-rescue image /dev/disk/by-id/usb-WDC_WD10EZEX-00BN5A0_0123456789AB-0:0 disk1-wd-1tb
```

The checks and the prompts run in the terminal, then the actual work starts
as the transient unit `disk-rescue-<name>`. It keeps running if the SSH
connection drops; the output goes to the journal.

```bash
journalctl -fu disk-rescue-disk1-wd-1tb
```

```bash
systemctl stop disk-rescue-disk1-wd-1tb
```

Stopping is safe: ddrescue writes its map file on SIGTERM.

**Optional: in the foreground, e.g. in tmux**

```bash
tmux new -s rescue
```

```bash
disk-rescue image --foreground /dev/disk/by-id/usb-WDC_WD10EZEX-00BN5A0_0123456789AB-0:0 disk1-wd-1tb
```

Detach with `Ctrl-b d`, reattach with `tmux attach -t rescue`. Same steps,
same files - only the progress display of ddrescue is live in the terminal.
Both ways share a lock, so a name cannot be imaged twice at the same time.

**What happens:** two ddrescue passes with the same map file.

1. Everything that reads easily; bad areas are skipped (`--no-scrape`).
2. The skipped areas sector by sector, then up to 3 retries of what is still
   unreadable (`--retry-passes=3`).

At the end: `summary.txt` (how much was read, how much not), a SHA-256
checksum of the image, the image is made read-only (`chmod 0444`).

**Interrupted?** Adapter reset, reboot, stopped unit: run the same `image`
command again. ddrescue continues where the map file says.

**Options**

- `--no-direct`: if ddrescue says direct disc access is not available
  (some USB adapters). Without it, a bad sector costs a whole cached page.
- `--yes`: no prompt when the free space looks too small.

### 3. Status

```bash
disk-rescue status
```

Each image with its state (running, stopped, finished), the ddrescue summary
and the free space.

### 4. Work with the images

```bash
disk-rescue mount disk1-wd-1tb
```

Attaches the image read-only as a loop device (with the sector size the disk
reported - behind a USB adapter that can be 4096, and the partition table
only fits with the same size) and mounts every partition read-only under
`/mnt/rescue/<name>/p1`, `p2`, ... (`DISK_RESCUE_MNT` changes the base).
NTFS is mounted with the kernel's ntfs3; if Windows left the volume
hibernated or unclean, ntfs-3g mounts it read-only instead.

Copy what is needed, e.g. the photos:

```bash
rsync -a --info=progress2 /mnt/rescue/disk1-wd-1tb/p2/Users/ /data/photos-import/disk1/
```

```bash
disk-rescue umount disk1-wd-1tb
```

**Deleted files:** `photorec` (from `testdisk`) on the image file, never on the
original. Write the results to a different directory than the image:

```bash
mkdir -p /data/rescue/disk1-wd-1tb/photorec
```

```bash
photorec /log /d /data/rescue/disk1-wd-1tb/photorec/ /data/rescue/disk1-wd-1tb/disk1-wd-1tb.img
```

## Files per disk

`/data/rescue/<name>/`:

| File | Content |
|---|---|
| `<name>.img` | the image (read-only once finished) |
| `<name>.map` | ddrescue's map: which areas were read, which not |
| `<name>.img.sha256` | checksum of the finished image |
| `info.txt` | model, serial, size, sector sizes, by-id path, start/end |
| `smart-<timestamp>.txt` | full SMART report at every start |
| `partition-table.txt`, `lsblk.txt`, `blkid.txt` | layout of the original |
| `summary.txt` | the ddrescue result |

Check an image later:

```bash
cd /data/rescue/disk1-wd-1tb && sha256sum -c disk1-wd-1tb.img.sha256
```

## USB-SATA adapters

- **3.5" disks need the adapter's own power supply**; USB power is not
  enough and causes resets mid-read.
- **One disk at a time** on one adapter/hub - the reads are long and the
  disks get warm.
- **SMART** through the adapter needs SAT pass-through. The script retries
  with `-d sat`; if `check` still shows no SMART data, the adapter cannot
  pass it through - imaging works anyway.
- **Resets** (`dmesg` shows `uas` or `usb reset` errors): run `image` again,
  it resumes. If they repeat, the adapter's UAS mode is often the cause; a
  different adapter or a USB 2 port helps.

## Automatic reboots

A reboot stops a running image; run `image` again afterwards, it resumes
(and sets the disk read-only again). On NixOS with
`system.autoUpgrade.allowReboot`, `image` warns when `nixos-upgrade.timer` is
active. To keep a long run in one piece:

```bash
systemctl stop nixos-upgrade.timer
```

```bash
systemctl start nixos-upgrade.timer
```

## License

MIT
