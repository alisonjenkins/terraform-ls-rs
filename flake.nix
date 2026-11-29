{
  description = "terraform-ls-rs — a high-performance Rust replacement for terraform-ls";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";

    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    crane = {
      url = "github:ipetkov/crane";
    };
  };

  outputs =
    { nixpkgs
    , flake-utils
    , fenix
    , crane
    , ...
    }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs {
          inherit system;
          overlays = [ fenix.overlays.default ];
        };

        # Pinned to the exact version in rust-toolchain.toml (reproducible
        # across `nix flake update`s of fenix). Update the sha256 when bumping
        # the channel; `nix eval` prints the expected hash on mismatch.
        #
        # The channel manifest is fetched with builtins.fetchurl, not
        # fenix.fromToolchainFile's pkgs.fetchurl. Reading the manifest is
        # import-from-derivation, and a pkgs.fetchurl derivation can only be
        # built on its own system, so evaluating this flake for aarch64-linux
        # on an x86_64-linux machine with no builder for it failed unless the
        # file happened to be in the store already. builtins.fetchurl is
        # fetched by the evaluator itself, on any system.
        toolchainFile = (builtins.fromTOML (builtins.readFile ./rust-toolchain.toml)).toolchain;
        channel = pkgs.fenix.fromManifestFile (builtins.fetchurl {
          url = "https://static.rust-lang.org/dist/channel-rust-${toolchainFile.channel}.toml";
          sha256 = "sha256-p8h3Sl/YRByZfZTAKXdsvF6xEenXKrXSVvpphmZENH4=";
        });
        # Same component set fromToolchainFile picks: the profile's
        # components plus the ones rust-toolchain.toml lists.
        rustToolchain = pkgs.fenix.combine (map (component: channel.${component})
          (builtins.filter (component: channel ? ${component})
            (pkgs.lib.unique (channel.manifest.profiles.${toolchainFile.profile or "default"}
              ++ toolchainFile.components or [ ]))));

        craneLib = (crane.mkLib pkgs).overrideToolchain rustToolchain;

        # Include Cargo sources plus runtime assets compiled into the
        # binary via include_bytes! (the bundled function signatures).
        src = pkgs.lib.fileset.toSource {
          root = ./.;
          fileset = pkgs.lib.fileset.unions [
            (craneLib.fileset.commonCargoSources ./.)
            ./schemas
            # Vendored tfplugin protobuf definitions consumed by
            # tfls-provider-protocol/build.rs via tonic-build.
            ./crates/tfls-provider-protocol/proto
            # Frozen registry-doc markdown loaded by integration tests via
            # include_str!; without these the sandboxed test/clippy builds
            # (cargoTest / cargoClippy --all-targets) fail to compile.
            ./crates/tfls-provider-protocol/tests/fixtures
            # Example Terraform workspace read by tfls-engine's workspace
            # tests and tfls-cli's lint_cli tests at runtime; the crane
            # source filter drops non-Rust files unless listed here.
            ./crates/tfls-engine/tests/fixtures
          ];
        };

        commonArgs = {
          inherit src;
          strictDeps = true;

          nativeBuildInputs = with pkgs; [
            pkg-config
            protobuf # tonic-build needs protoc for the tfplugin6 protos
          ] ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [
            # Faster linker; link time dominates clean builds of the many
            # workspace bin/test targets. Linux only (mold doesn't target macOS).
            mold
          ];

          buildInputs = with pkgs; [
            openssl
          ] ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isDarwin [
            pkgs.libiconv
          ];

          # tonic-build reads PROTOC at build time; make it explicit so the
          # sandboxed nix build uses the pinned protobuf package rather than
          # whatever (if anything) is on $PATH.
          PROTOC = "${pkgs.protobuf}/bin/protoc";

          # Several unit tests construct a reqwest::Client eagerly (before any
          # offline doc lookup). reqwest's TLS backend aborts at construction if
          # no system CA bundle is present, which the build sandbox lacks — point
          # it at the cacert bundle so `cargoTest` runs offline.
          SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";

          # Link with mold on Linux (see nativeBuildInputs).
          RUSTFLAGS = pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux
            "-C link-arg=-fuse-ld=mold";

          # Checks (clippy / test) build the dev+test profiles; debuginfo there
          # is dead weight — drop it to cut codegen time and artifact size. The
          # release binary (buildPackage, release profile) is untouched.
          CARGO_PROFILE_DEV_DEBUG = "0";
          CARGO_PROFILE_TEST_DEBUG = "0";
        };

        cargoArtifacts = craneLib.buildDepsOnly commonArgs;

        tfls = craneLib.buildPackage (commonArgs // {
          inherit cargoArtifacts;
          pname = "terraform-ls-rs";
          cargoExtraArgs = "--package tfls-cli";
          meta = with pkgs.lib; {
            description = "High-performance Rust Terraform language server";
            license = licenses.mpl20;
            mainProgram = "tfls";
          };
        });
      in
      {
        checks = {
          inherit tfls;

          tfls-clippy = craneLib.cargoClippy (commonArgs // {
            inherit cargoArtifacts;
            cargoClippyExtraArgs = "--workspace --all-targets -- --deny warnings";
          });

          tfls-fmt = craneLib.cargoFmt {
            src = commonArgs.src;
          };

          tfls-tests = craneLib.cargoNextest (commonArgs // {
            inherit cargoArtifacts;
            partitions = 1;
            partitionType = "count";
          });
        };

        packages = {
          default = tfls;
          tfls = tfls;
        };

        apps.default = flake-utils.lib.mkApp {
          drv = tfls;
          name = "tfls";
        };

        apps.tfls-lint = flake-utils.lib.mkApp {
          drv = tfls;
          name = "tfls-lint";
        };

        devShells.default = pkgs.mkShell {
          inputsFrom = [ tfls ];

          packages = with pkgs; [
            rustToolchain
            rust-analyzer
            opentofu
            cargo-watch
            cargo-nextest
            cargo-edit
            cargo-audit
            cargo-deny
            # prek: Rust reimplementation of pre-commit. Runs the git hooks
            # defined in .pre-commit-config.yaml (rustfmt check). Installed
            # into .git/hooks by the shellHook below.
            prek
            # sccache: cache rustc invocations across `cargo build`
            # / `cargo test` runs in this shell. Configured via
            # the `env` block below to point at
            # `~/.cache/sccache`. First entry into the shell on a
            # cold cache compiles normally; subsequent rebuilds
            # of unchanged crates short-circuit through the cache.
            #
            # Stats: `sccache --show-stats`. Wipe: `rm -rf
            # ~/.cache/sccache`.
            sccache
          ];

          env = {
            RUST_SRC_PATH = "${rustToolchain}/lib/rustlib/src/rust/library";
            RUST_BACKTRACE = "1";
            # Link with mold locally too (mold is pulled in via inputsFrom).
            RUSTFLAGS = pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux
              "-C link-arg=-fuse-ld=mold";
            # Wire sccache as the rustc front-end. `cargo` honours
            # `RUSTC_WRAPPER` for every rustc invocation it would
            # otherwise spawn directly.
            RUSTC_WRAPPER = "${pkgs.sccache}/bin/sccache";
            # cargo's own incremental compilation fights with
            # sccache's cache (sccache caches per-translation-unit
            # outputs that cargo would otherwise overwrite via
            # incremental stamps); disabling incremental lets
            # sccache do its job. sccache docs flag this as the
            # required combo.
            CARGO_INCREMENTAL = "0";
          };

          shellHook = ''
            # Wire up the prek-managed git hooks so commits are rustfmt-checked
            # with the pinned toolchain (see .pre-commit-config.yaml). Idempotent;
            # no-op outside a git work-tree or if prek is unavailable.
            if [ -e .git ] && command -v prek >/dev/null; then
              prek install >/dev/null 2>&1 || true
            fi
          '';
        };
      });
}
