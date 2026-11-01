# disk-rescue.sh with every tool it calls on PATH. writeShellApplication also
# runs shellcheck on it at build time.
{
  lib,
  writeShellApplication,
  coreutils,
  util-linux,
  gnused,
  gnugrep,
  gawk,
  findutils,
  systemd,
  ddrescue,
  smartmontools,
  ntfs3g,
  btrfs-progs,
}:

writeShellApplication {
  name = "disk-rescue";
  runtimeInputs = [
    coreutils
    util-linux
    gnused
    gnugrep
    gawk
    findutils
    systemd
    ddrescue
    smartmontools
    ntfs3g
    btrfs-progs
  ];
  text = builtins.readFile ./disk-rescue.sh;
  meta = {
    description = "Image old disks once with GNU ddrescue, then work from the images";
    homepage = "https://github.com/tioan/disk-rescue";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
}
