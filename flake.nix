{
  description = "zon2nix helps you package Zig project with Nix, by converting the dependencies in a build.zig.zon to a Nix expression.";

  inputs = {
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    zig-overlay = {
      url = "github:mitchellh/zig-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-darwin"
        "x86_64-linux"
      ];

      flake.herculesCI.ciSystems = [
        "aarch64-linux"
        "x86_64-linux"
      ];

      perSystem =
        {
          system,
          pkgs,
          ...
        }:
        let
          inherit (pkgs)
            callPackage
            mkShell
            stdenv
            zigpkgs
            zig_0_15
            ;

          wrapZig =
            zigNixpkgs: zigOverlay:
            stdenv.mkDerivation {
              inherit (zigOverlay) version;
              pname = zigOverlay.pname + "_meta+setup";

              propagatedBuildInputs = [ zigOverlay ];

              dontUnpack = true;
              dontBuild = true;

              env = {
                inherit (zigNixpkgs) zig_default_cpu_flag zig_default_optimize_flag;
              };

              inherit (zigNixpkgs) setupHook;

              meta = {
                inherit (zigNixpkgs.meta) platforms maintainers;
              };
            };

          zig_0_16 = zigpkgs.master-2026-02-03;
          zig_master = wrapZig zig_0_15 zigpkgs.master;
          zig_0_16_for_overlay = wrapZig zig_0_15 zig_0_16;
        in
        {
          _module.args.pkgs = import inputs.nixpkgs {
            inherit system;
            overlays = [
              inputs.zig-overlay.overlays.default
            ];
            config = { };
          };

          devShells = {
            default = mkShell { packages = [ zig_master ]; };
          };

          packages = {
            default = callPackage ./nix/package.nix { zig = zig_master; };
            overlay_0_16 = callPackage ./nix/package.nix { zig = zig_0_16_for_overlay; };
            overlay_0_16_debug = callPackage ./nix/package.nix {
              zig = zig_0_16_for_overlay;
              debug = true;
            };
          };
        };
    };
}
