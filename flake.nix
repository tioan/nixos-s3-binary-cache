{
  description = "A Nix binary cache in a plain S3 bucket for NixOS: substituter, skip-when-unreachable, and an upload that skips what cache.nixos.org has";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs =
    { nixpkgs, ... }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      module = ./modules/s3-binary-cache.nix;
    in
    {
      nixosModules = {
        default = module;
        s3-binary-cache = module;
      };

      packages = forSystems (pkgs: rec {
        upload = pkgs.callPackage ./upload/package.nix { };
        default = upload;
      });

      checks =
        forSystems (pkgs: {
          # flake8 runs while building it.
          upload = pkgs.callPackage ./upload/package.nix { };
        })
        // {
          x86_64-linux = {
            upload = nixpkgs.legacyPackages.x86_64-linux.callPackage ./upload/package.nix { };
            # NixOS VM test: Garage, the upload, a client substituting.
            vm = import ./tests/vm.nix {
              pkgs = nixpkgs.legacyPackages.x86_64-linux;
              inherit module;
            };
          };
        };

      formatter = forSystems (pkgs: pkgs.nixfmt-tree);
    };
}
