{
  inputs = {
    rust-toolchains.url = "github:giodamelio/rust-toolchains";
    nixpkgs.follows = "rust-toolchains/nixpkgs";
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    crate2nix = {
      url = "github:nix-community/crate2nix";
      flake = false;
    };
  };

  outputs = inputs @ {
    flake-parts,
    rust-toolchains,
    crate2nix,
    ...
  }:
    flake-parts.lib.mkFlake {inherit inputs;} {
      imports = [
        rust-toolchains.flakeModules.toolchain
        rust-toolchains.flakeModules.devshell
      ];

      systems = ["x86_64-linux" "aarch64-linux" "aarch64-darwin"];

      perSystem = {
        config,
        lib,
        pkgs,
        ...
      }: let
        toolchain = config.rust-toolchains.buildToolchain;
        # Leaves out this fork's Nix files, so that editing them does not
        # rebuild every local crate.
        repoSrc = lib.fileset.toSource {
          root = ./.;
          fileset = lib.fileset.difference ./. (lib.fileset.unions [
            ./flake.nix
            ./flake.lock
            ./.envrc
            ./nix
          ]);
        };
        crate2nixSrc = pkgs.applyPatches {
          name = "crate2nix-source";
          src = crate2nix;
          patches = [./nix/crate2nix-target-dependencies.patch];
        };
        cargoNix = (import "${crate2nixSrc}/tools.nix" {inherit pkgs;}).appliedCargoNix {
          name = "golem";
          src = ./.;
          manifestsOnly = true;
          # Takes crate2nix's buildRustCrate under baseConfig 0.16, whose file
          # names tell apart the two builds of a crate that build-override makes.
          embedLib = false;
          cargo = toolchain;
          inherit crate2nixConfig;
        };
        crate2nixConfig = {
          baseConfig = "0.16";
          toolchain.package = _: toolchain;
          # Build scripts and include_str! reach into sibling directories
          # (proto, openapi, sdks, golem-skills), so every local crate sees the
          # whole repository.
          localCrates = {
            src = repoSrc;
            workspaceMember = true;
          };
          # Their build scripts run `git describe`, which falls back to 0.0.0
          # outside a checkout but fails when git is missing.
          crates.golem-common.nativeBuildInputs = [pkgs.git];
          crates.golem-cli.nativeBuildInputs = [pkgs.git];
          # With cargo's default of 16, rustc's LLVM phase for this crate takes
          # more memory than a 64 GB machine has.
          cargoProfiles.release.package.golem-worker-executor.codegen-units = 4;
        };
        # golem embeds the built-in tools, so that it needs no download or
        # checkout to provision them. golem-cli builds the tools, so golem
        # comes from a second instance whose config can refer to them.
        embeddingCargoNix = cargoNix.override {
          rootFeatures = ["default" "embed-builtin-artifacts"];
          crate2nixConfig = lib.recursiveUpdate crate2nixConfig {
            # Its build script reads each artifact from the path that
            # builtin-artifacts.json gives, relative to the repository.
            crates.golem-registry-service.preConfigure = lib.concatStrings (lib.mapAttrsToList
              (id: file: "install -Dm644 ${file} ../${builtinArtifacts.${id}.path}\n")
              builtinTools.files);
          };
        };
        builtinTools = import ./nix/builtin-tools.nix {
          inherit lib pkgs rust-toolchains;
          root = ./.;
          buildToolchain = toolchain;
          golemCli = cargoNix.workspaceMembers.golem-cli.build;
        };
        builtinArtifacts = lib.importJSON ./builtin-artifacts.json;
      in {
        rust-toolchains.channel = "nightly";
        rust-toolchains.devShell.packages = [pkgs.crate2nix];

        packages =
          {
            golem = embeddingCargoNix.workspaceMembers.golem.build;
            golem-cli = cargoNix.workspaceMembers.golem-cli.build;
          }
          // builtinTools.packages;
      };
    };
}
