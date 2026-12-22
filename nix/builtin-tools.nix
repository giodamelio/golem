# The built-in tool and plugin components that builtin-artifacts.json lists,
# one derivation each, built like their golem.yaml build commands.
{
  lib,
  pkgs,
  root,
  rust-toolchains,
  buildToolchain,
  golemCli,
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

  rustPlatform = pkgs.makeRustPlatform {
    cargo = buildToolchain;
    rustc = buildToolchain;
  };

  # The version that .github/actions/setup-wasm-component-tools installs.
  wasiSdk = let
    release =
      {
        x86_64-linux = {
          suffix = "x86_64-linux";
          hash = "sha256-UmQN3hNZm/EnqVSZ5h1tZAJWEZRW0a+Il6tnJbzz2Jw=";
        };
        aarch64-linux = {
          suffix = "arm64-linux";
          hash = "sha256-R/zK2LJJjyI54F4RFcP/xlK/N+feL4j7ZLLWY8l2zi0=";
        };
        aarch64-darwin = {
          suffix = "arm64-macos";
          hash = "sha256-4eUp6iJrHbC0MDJ4Cd6ukka1gPo8rjLTHILf53AjNYc=";
        };
      }
      .${
        system
      };
  in
    pkgs.stdenv.mkDerivation {
      pname = "wasi-sdk";
      version = "25.0";
      src = pkgs.fetchurl {
        url = "https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-25/wasi-sdk-25.0-${release.suffix}.tar.gz";
        inherit (release) hash;
      };
      nativeBuildInputs = lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.autoPatchelfHook;
      buildInputs = lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.stdenv.cc.cc.lib;
      dontConfigure = true;
      dontBuild = true;
      installPhase = "cp -r . $out";
    };

  # The version that the GitHub workflows install as WASM_RQUICKJS_VERSION.
  wasmRquickjs = rustPlatform.buildRustPackage rec {
    pname = "wasm-rquickjs-cli";
    version = "0.5.7";
    src = pkgs.fetchCrate {
      inherit pname version;
      hash = "sha256-Ssj3KwHM48BRq58wSVAro3oSMa1S5WigpoK1GEnVdOE=";
    };
    cargoHash = "sha256-r4/jPVzVzlmjNVISn0yhhCKHE04MqUSk7PPvl7NbrUo=";
    nativeBuildInputs = [pkgs.pkg-config];
    buildInputs = [pkgs.zstd];
    doCheck = false;
  };

  sourceOf = paths:
    lib.fileset.toSource {
      inherit root;
      fileset = lib.fileset.unions (map (path: root + "/${path}") paths);
    };

  # The TypeScript SDK with its pnpm dependencies, built and with the agent
  # template wrapper crates generated, like its build-agent-template script.
  tsSdkWrappers = pkgs.stdenv.mkDerivation (finalAttrs: {
    pname = "golem-ts-sdk-wrappers";
    version = "0.0.0";
    src = sourceOf ["sdks/ts" "sdks/javascript" "sdks/http-contract"];
    pnpmRoot = "sdks/ts";
    pnpmDeps = pkgs.fetchPnpmDeps {
      inherit (finalAttrs) pname version src;
      sourceRoot = "${finalAttrs.src.name}/sdks/ts";
      pnpm = pkgs.pnpm_10;
      fetcherVersion = 5;
      hash = "sha256-1HIs2gBPV0Ao+ms4TObvrcTjABMXntwsuU9Gg7sf6rM=";
    };
    nativeBuildInputs = [pkgs.nodejs_24 pkgs.pnpm_10 pkgs.pnpmConfigHook wasmRquickjs];
    buildPhase = ''
      runHook preBuild
      cd sdks/ts
      pnpm --filter @golemcloud/golem-ts-sdk run build
      pnpm --filter @golemcloud/golem-ts-sdk run generate-agent-template
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      cp -r . $out
      runHook postInstall
    '';
    # The SDK links @golemcloud/http-contract from sdks/http-contract, which
    # the consumers of this output put next to it.
    dontCheckForBrokenSymlinks = true;
  });

  # wasm-rquickjs leaves out its lock when the generator adds dependencies,
  # and upstream resolves the wrappers afresh on each build. This fork pins
  # them in its own lock. To regenerate it, copy the agent-template directory
  # of golem-ts-sdk-wrappers into sdks/ts/packages/golem-ts-sdk and run
  # `cargo generate-lockfile` in it.
  agentTemplateLock = ./ts-agent-template.Cargo.lock;

  # The SDK package with agent_guest.wasm and oplog_processor_guest.wasm,
  # compiled from the wrapper crates like compile-agent-templates.mjs.
  tsSdk = pkgs.stdenv.mkDerivation {
    pname = "golem-ts-sdk";
    version = "0.0.0";
    src = sourceOf (["Cargo.toml" "LICENSE" "sdks/http-contract"]
      ++ lib.subtractLists ["builtin-tools/git" "sdks/ts"] artifacts.git_tool.inputs);
    cargoRoot = "sdks/ts/packages/golem-ts-sdk/agent-template";
    cargoDeps = rustPlatform.importCargoLock {
      lockFile = agentTemplateLock;
      allowBuiltinFetchGit = true;
    };
    nativeBuildInputs = [pkgs.nodejs_24 toolchain pkgs.rustPlatform.cargoSetupHook];
    WASI_SDK = wasiSdk;
    WASI_SDK_PATH = wasiSdk;
    CC_wasm32_wasip2 = "${wasiSdk}/bin/clang";
    AR_wasm32_wasip2 = "${wasiSdk}/bin/llvm-ar";
    LIBCLANG_PATH = "${pkgs.llvmPackages.libclang.lib}/lib";
    postPatch = ''
      cp -r ${tsSdkWrappers} sdks/ts
      chmod -R u+w sdks/ts
      cp ${agentTemplateLock} $cargoRoot/Cargo.lock
    '';
    buildPhase = ''
      runHook preBuild
      # cargoSetupHook points these -sys crates at host libraries, but the
      # wasm32 wrappers build their vendored C sources with the WASI SDK.
      unset ZSTD_SYS_USE_PKG_CONFIG LIBSQLITE3_SYS_USE_PKG_CONFIG LIBZ_SYS_STATIC
      cd sdks/ts/packages/golem-ts-sdk
      export CARGO_TARGET_DIR=$PWD/target
      node scripts/compile-agent-templates.mjs
      node scripts/copy-agent-template.mjs
      rm -rf target agent-template oplog-processor-template
      cd ../../../..
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      cp -r sdks/ts $out
      runHook postInstall
    '';
    inherit (tsSdkWrappers) dontCheckForBrokenSymlinks;
  };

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
  # The TypeScript tools, built like their Makefile.toml tasks without the
  # verification and test steps.
  mkJsTool = {
    dir,
    npmDepsHash,
    copyCommands,
    npmScripts ? [],
  }: let
    ids = builtins.attrNames copyCommands;
  in
    pkgs.stdenv.mkDerivation {
      pname = "golem-builtin-${dir}";
      version = "0.0.0";
      src = sourceOf ["LICENSE" "builtin-tools/${dir}" "sdks/javascript" "sdks/http-contract"];
      npmRoot = "builtin-tools/${dir}";
      npmDeps = pkgs.fetchNpmDeps {
        name = "golem-builtin-${dir}-npm-deps";
        src = root + "/builtin-tools/${dir}";
        hash = npmDepsHash;
      };
      nativeBuildInputs = [pkgs.nodejs_24 pkgs.npmHooks.npmConfigHook pkgs.writableTmpDirAsHomeHook golemCli];
      # golem-cli runs its own npm install; the tasks install with --ignore-scripts.
      npm_config_ignore_scripts = "true";
      # golem-cli loads the system CA certificates at startup, even to build.
      SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      postPatch = ''
        cp -r ${tsSdk} sdks/ts
        chmod -R u+w sdks/ts
      '';
      buildPhase = ''
        runHook preBuild
        pushd builtin-tools/${dir}
        ${lib.concatMapStringsSep "\n" (script: "npm run ${script}") npmScripts}
        golem-cli build -P optimized --force-build --yes
        ${lib.concatMapStringsSep "\n" (id: "golem-cli exec -P optimized ${copyCommands.${id}}") ids}
        popd
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        ${lib.concatMapStringsSep "\n" (id: "install -Dm644 ${artifacts.${id}.path} $out/${baseNameOf artifacts.${id}.path}") ids}
        runHook postInstall
      '';
    };
  jsTsTools = mkJsTool {
    dir = "js-ts-tools";
    npmDepsHash = "sha256-sKhYoFVmPskzItqBgFcONKt4T9gSs8SbH7EwFNaBBEU=";
    npmScripts = ["build:upstream"];
    copyCommands = {
      javascript_tools = "copy-javascript";
      typescript_tools = "copy-typescript";
    };
  };

  tools =
    {
      javascript_tools = jsTsTools;
      typescript_tools = jsTsTools;
      git_tool = mkJsTool {
        dir = "git";
        npmDepsHash = "sha256-j3coosWDpuIHpAZe78XrtNycgu0uYclBfF0gEnFxc/k=";
        copyCommands.git_tool = "copy";
      };
    }
    // rustTools;

  rustTools = lib.mapAttrs mkTool {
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
  };
in {
  inherit toolchain;

  packages =lib.listToAttrs (map (drv: lib.nameValuePair drv.pname drv)
    ([wasiSdk wasmRquickjs tsSdkWrappers tsSdk] ++ lib.unique (builtins.attrValues tools)));

  # The built file of each artifact, by its ID in builtin-artifacts.json.
  files = lib.mapAttrs (id: entry: "${tools.${id}}/${baseNameOf entry.path}") artifacts;
}
