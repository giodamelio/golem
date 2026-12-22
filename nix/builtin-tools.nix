# The built-in tool and plugin components that builtin-artifacts.json lists,
# one derivation each, built like their golem.yaml build commands.
{
  lib,
  pkgs,
  root,
  rust-toolchains,
  buildToolchain,
}: let
  inherit (pkgs.stdenv.hostPlatform) system;
  fenix = rust-toolchains.inputs.fenix.packages.${system};

  # The wasm32-wasip2 standard library of the same nightly as buildToolchain,
  # until rust-toolchains can add targets to its toolchains itself.
  nightlyPin = lib.importJSON "${rust-toolchains}/nightly.json";
  nightlyManifest = builtins.fetchurl {inherit (nightlyPin) url sha256;};
  toolchain = fenix.combine [
    buildToolchain
    (fenix.targets.wasm32-wasip2.fromManifestFile nightlyManifest).rust-std
  ];

  artifacts = lib.importJSON (root + "/builtin-artifacts.json");

  # The first input of each artifact is its Cargo workspace; the others are the
  # path dependencies it builds against.
  mkTool = id: {
    wasm,
    cargoArgs ? [],
  }: let
    entry = artifacts.${id};
    dir = builtins.head entry.inputs;
  in
    pkgs.stdenv.mkDerivation {
      pname = "golem-builtin-${entry.component}";
      version = "0.0.0";
      src = lib.fileset.toSource {
        inherit root;
        # Path dependencies inherit `workspace = true` settings from the root
        # manifest, and the tools' license-file points at the root LICENSE.
        fileset = lib.fileset.unions ([
            (root + "/Cargo.toml")
            (root + "/LICENSE")
          ]
          ++ map (input: root + "/${input}") entry.inputs);
      };
      cargoRoot = dir;
      cargoDeps = pkgs.rustPlatform.importCargoLock {
        lockFile = root + "/${dir}/Cargo.lock";
        allowBuiltinFetchGit = true;
      };
      nativeBuildInputs = [toolchain pkgs.rustPlatform.cargoSetupHook];
      buildPhase = ''
        runHook preBuild
        cd ${dir}
        cargo build --offline --locked --release --target wasm32-wasip2 ${lib.escapeShellArgs cargoArgs}
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        install -Dm644 target/wasm32-wasip2/release/${wasm} $out/${baseNameOf entry.path}
        runHook postInstall
      '';
    };
in
  lib.mapAttrs mkTool {
    web_fetch.wasm = "golem_web_fetch.wasm";
    filesystem_tools.wasm = "golem_filesystem_tools.wasm";
    otlp_exporter.wasm = "otlp_exporter.wasm";
    bash = {
      wasm = "golem_bash.wasm";
      cargoArgs = ["--package" "golem-bash-tool" "--lib"];
    };
    python = {
      wasm = "golem_python.wasm";
      cargoArgs = ["--lib"];
    };
  }
