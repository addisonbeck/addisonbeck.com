{
  description = "addisonbeck.com static site";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    rust-overlay.url = "github:oxalica/rust-overlay";
    rust-overlay.inputs.nixpkgs.follows = "nixpkgs";
    treefmt-nix.url = "github:numtide/treefmt-nix";
    treefmt-nix.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = {
    self,
    nixpkgs,
    flake-utils,
    rust-overlay,
    treefmt-nix,
  }:
    flake-utils.lib.eachDefaultSystem (
      system: let
        overlays = [(import rust-overlay)];
        pkgs = import nixpkgs {inherit system overlays;};
        rustToolchain = pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml;

        # Wrapper that calls the project-local prettier so plugins (prettier-plugin-astro,
        # prettier-plugin-svelte) resolve from site/node_modules rather than the nix store.
        # Auto-installs site deps on first run (frozen lockfile) so `nix fmt` works without
        # entering nix develop. node is put on PATH for lifecycle scripts and the .bin shims.
        sitePrettier = pkgs.writeShellScriptBin "site-prettier" ''
          ROOT="$(git rev-parse --show-toplevel)"
          export PATH="${pkgs.nodejs_24}/bin:$PATH"
          if [ ! -f "$ROOT/site/node_modules/.bin/prettier" ]; then
            echo "site-prettier: installing pnpm deps in site/ (frozen lockfile)..." >&2
            (cd "$ROOT/site" && ${pkgs.pnpm}/bin/pnpm install --frozen-lockfile --silent)
          fi
          # treefmt passes paths relative to project root; absolutize them before
          # cd-ing into site/ so prettier finds both files and node_modules plugins.
          ARGS=()
          for arg in "$@"; do
            case "$arg" in
              -*) ARGS+=("$arg") ;;
              *) ARGS+=("$ROOT/$arg") ;;
            esac
          done
          cd "$ROOT/site"
          exec "$ROOT/site/node_modules/.bin/prettier" "''${ARGS[@]}"
        '';

        treefmtEval = treefmt-nix.lib.evalModule pkgs {
          # Use flake.nix (always present at the real repo root, in both a normal
          # clone and every git worktree) instead of the default .git/config, which
          # does not exist in a worktree's .git (a gitlink file, not a directory).
          projectRootFile = "flake.nix";

          # Nix formatter
          programs.alejandra.enable = true;

          # Rust formatter — uses `rustfmt` from PATH so the rust-overlay toolchain
          # version is used rather than a hardcoded nixpkgs rustfmt.
          settings.formatter.rustfmt = {
            command = "rustfmt";
            options = [
              "--edition"
              "2021"
            ];
            includes = ["*.rs"];
          };

          # Web formatter — delegates to the project-local prettier so astro/svelte
          # plugins are available.
          settings.formatter.prettier = {
            command = "${sitePrettier}/bin/site-prettier";
            options = ["--write"];
            includes = [
              "*.astro"
              "*.svelte"
              "*.ts"
              "*.mjs"
              "*.css"
              "*.json"
            ];
          };

          # Exclude generated/cached artifacts and lockfiles from formatting.
          settings.global.excludes = [
            "export-cache/**"
            "rendered/**"
            "target/**"
            "site/dist/**"
            "site/node_modules/**"
            "*.lock"
            "flake.lock"
            "package-lock.json"
          ];
        };
      in {
        packages.org-roam-export-el = pkgs.stdenv.mkDerivation {
          name = "org-roam-export-el";
          src = ./scripts/org-roam-export.el;
          phases = ["installPhase"];
          installPhase = "cp $src $out";
        };

        # Expose as `nix fmt` target.
        formatter = treefmtEval.config.build.wrapper;

        devShells.default = pkgs.mkShell {
          name = "addisonbeck-devshell";
          buildInputs = with pkgs; [
            rustToolchain
            nodejs_24
            pnpm
            just
            rsync
            fswatch
            libwebp
            poppler-utils
            treefmtEval.config.build.wrapper
          ];
          shellHook = ''
                        echo "addisonbeck.com devshell"
                        echo "Rust: $(rustc --version)"
                        echo "Node: $(node --version)"
                        export PATH="$PWD/scripts:$PATH"
                        if [ -d "$HOME/.cache/org-roam-export" ]; then
                          echo "Syncing org-roam export cache → export-cache/..."
                          rsync -a --delete "$HOME/.cache/org-roam-export/" export-cache/
                          echo "Export cache synced."
                        else
                          echo "Warning: ~/.cache/org-roam-export not found — export-cache/ may be stale"
                        fi
                        # Ensure site node_modules are present so prettier plugins resolve correctly.
                        if [ ! -d site/node_modules ]; then
                          echo "Installing site dependencies (pnpm, frozen lockfile)..."
                          (cd site && pnpm install --frozen-lockfile)
                        fi
                        # Install pre-commit hook that resolves treefmt via PATH (available
                        # inside `nix develop`) so it survives `nix-collect-garbage` instead
                        # of baking in a literal Nix store path.
                        if [ -d .git/hooks ]; then
                          cat > .git/hooks/pre-commit << 'HOOK'
            #!/usr/bin/env bash
            set -euo pipefail
            if ! command -v treefmt >/dev/null 2>&1; then
              echo "pre-commit: treefmt not found on PATH. Run inside 'nix develop'." >&2
              exit 1
            fi
            treefmt
            git add -u
            HOOK
                          chmod +x .git/hooks/pre-commit
                        fi
                        just --list 2>/dev/null || true
          '';
        };
      }
    );
}
