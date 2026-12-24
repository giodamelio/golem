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
          patches = [
            ./nix/crate2nix-target-dependencies.patch
            # Leaves golem's embed-builtin-artifacts feature out of the other
            # members, so that golem shares their builds with golem-cli's.
            ./nix/crate2nix-member-root-features.patch
          ];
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
          crates.golem-common.nativeBuildInputs = [gitDescribe];
          crates.golem-cli.nativeBuildInputs = [gitDescribe];
          # With cargo's default of 16, rustc's LLVM phase for this crate takes
          # more memory than a 64 GB machine has.
          cargoProfiles.release.package.golem-worker-executor.codegen-units = 4;
          # The thin LTO of upstream's release profile takes most of the half
          # hour that golem's final build does. An optimized package can set
          # it back to "thin" with its own crate2nixConfig.
          cargoProfiles.release.lto = false;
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
        # The build scripts of golem-common and golem-cli take the version from
        # `git describe --tags`, but the source here has no repository and the
        # flake sees no tags. The version names the source rather than the
        # commit, so that a commit of only this fork's Nix files rebuilds
        # nothing.
        version = "0.0.0-src.${builtins.substring 0 7 (baseNameOf repoSrc)}";
        gitDescribe = pkgs.writeShellScriptBin "git" ''
          if [ "''${1-}" = describe ]; then
            echo "v${version}"
          else
            echo "git: only describe is available in the Nix build" >&2
            exit 1
          fi
        '';
        # golem-cli builds components with these when PATH has none of its own.
        withComponentToolchains = drv:
          pkgs.symlinkJoin {
            inherit (drv) name;
            paths = [drv];
            # Otherwise nix run takes the program from the name, rust_golem.
            meta.mainProgram = drv.crateName;
            nativeBuildInputs = [pkgs.makeWrapper];
            postBuild = ''
              for program in $out/bin/*; do
                wrapProgram $program --suffix PATH : ${lib.makeBinPath [pkgs.nodejs_24 builtinTools.toolchain]}
              done
            '';
          };
        # Unlike lib.addMetaAttrs, keeps the derivation, which is then the same
        # as golem's own dependency on the crate.
        service = member: program: member.build // {meta = member.build.meta // {mainProgram = program;};};
        # The binaries of upstream's release archive, one for each image of a
        # distributed cluster. Upstream also builds the shard manager with its
        # kubernetes feature, an opt-in health check mode, but that changes the
        # features of 115 shared crates; the default gRPC health check works on
        # Kubernetes too.
        services = {
          golem-registry-service = service embeddingCargoNix.workspaceMembers.golem-registry-service "golem-registry-service";
          golem-shard-manager = service cargoNix.workspaceMembers.golem-shard-manager "golem-shard-manager";
          golem-worker-service = service cargoNix.workspaceMembers.golem-worker-service "golem-worker-service";
          golem-component-compilation-service = service cargoNix.workspaceMembers.golem-component-compilation-service "golem-component-compilation-service";
          golem-worker-executor = service cargoNix.workspaceMembers.golem-worker-executor "worker-executor";
          golem-xfs-quotad = service cargoNix.workspaceMembers.golem-xfs-quotad "golem-xfs-quotad";
        };
      in {
        rust-toolchains.channel = "nightly";
        rust-toolchains.devShell.packages = [pkgs.crate2nix];

        packages =
          {
            golem = withComponentToolchains embeddingCargoNix.workspaceMembers.golem.build;
            golem-cli = withComponentToolchains cargoNix.workspaceMembers.golem-cli.build;
          }
          // builtinTools.packages
          // services
          // {default = config.packages.golem;};

        # Kept out of the default shell: the binaries take the whole repository
        # as source, so direnv would rebuild them after every edit.
        devShells.golem = pkgs.mkShell {
          packages = with config.packages; [golem golem-cli wasm-rquickjs-cli];
        };
      };
    };
}
