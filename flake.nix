{
  description = "Image old disks once with GNU ddrescue, then work from the images";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAllSystems (pkgs: rec {
        disk-rescue = pkgs.callPackage ./package.nix { };
        default = disk-rescue;
      });

      # programs.disk-rescue.enable = true puts disk-rescue and testdisk
      # (photorec) on the system. Built with the host's own nixpkgs.
      nixosModules.default =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        {
          options.programs.disk-rescue.enable = lib.mkEnableOption "disk-rescue and testdisk (photorec)";

          config = lib.mkIf config.programs.disk-rescue.enable {
            environment.systemPackages = [
              (pkgs.callPackage ./package.nix { })
              pkgs.testdisk
            ];
          };
        };

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
