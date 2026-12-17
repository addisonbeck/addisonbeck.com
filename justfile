# addisonbeck.com build orchestration
# Run `just --list` to see all recipes

# Default: show available commands
default:
    @just --list

# Render org-roam export to HTML fragments
render:
    cargo run --release --manifest-path renderer/Cargo.toml -- \
        --input export-cache \
        --output rendered

# Astro build + Pagefind index (assumes render has already run)
site-build:
    cd site && pnpm run build

# Build full site: render then Astro build
build: render
    cd site && pnpm install --frozen-lockfile && pnpm run build

# Update all dependencies: nix flake, npm, cargo
update-deps:
    scripts/flake-update-cooldown.sh
    cd site && grep -Eq '^minimumReleaseAge: *[1-9]' pnpm-workspace.yaml && grep -Eq '^strictDepBuilds: *true' pnpm-workspace.yaml || { echo "error: site/pnpm-workspace.yaml must set minimumReleaseAge and strictDepBuilds: true; refusing to update" >&2; exit 1; }
    cd site && pnpm update
    cargo update --manifest-path renderer/Cargo.toml

# Upgrade all dependencies to absolute latest, including major version bumps
upgrade-deps:
    scripts/flake-update-cooldown.sh
    cd site && grep -Eq '^minimumReleaseAge: *[1-9]' pnpm-workspace.yaml && grep -Eq '^strictDepBuilds: *true' pnpm-workspace.yaml || { echo "error: site/pnpm-workspace.yaml must set minimumReleaseAge and strictDepBuilds: true; refusing to upgrade" >&2; exit 1; }
    cd site && pnpm update --latest
    cargo update --manifest-path renderer/Cargo.toml

# Development: render then Astro dev server with file watchers
dev:
    #!/usr/bin/env bash
    set -euo pipefail
    just build
    (fswatch -o ~/.cache/org-roam-export/ | while read -r; do rsync -a --delete ~/.cache/org-roam-export/ export-cache/ && just render && just site-build; done) &
    CACHE_PID=$!
    (fswatch -o renderer/src/ | while read -r; do just render && just site-build; done) &
    RENDERER_PID=$!
    trap "kill $CACHE_PID $RENDERER_PID 2>/dev/null" EXIT
    cd site && pnpm run dev --host
