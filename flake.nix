{
  inputs = {
    rust-toolchains.url = "github:giodamelio/rust-toolchains";
    nixpkgs.follows = "rust-toolchains/nixpkgs";
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
  };

  outputs = inputs @ {
    flake-parts,
    rust-toolchains,
    ...
  }:
    flake-parts.lib.mkFlake {inherit inputs;} {
      imports = [
        rust-toolchains.flakeModules.toolchain
        rust-toolchains.flakeModules.devshell
      ];

      systems = ["x86_64-linux" "aarch64-linux" "aarch64-darwin"];

      perSystem = {pkgs, ...}: {
        rust-toolchains.channel = "nightly";
        rust-toolchains.devShell.packages = [pkgs.crate2nix];
      };
    };
}
