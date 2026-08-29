#!/usr/bin/env bash
# `zmp init <project-name> <target-dir> [--dep]` — scaffolds a standalone
# ZMP project: the "Counter" starter domain (tools/init/template/) plus
# either (default) a vendored copy of the current runtime/zmp-std/genabi
# taken at scaffold time, or (`--dep`) a real `build.zig.zon` dependency
# on this ZMP checkout via a `path` entry — Phase 2's "a project depends
# on ZMP by version instead of owning a frozen copy" step, with the one
# real limitation a `path` dependency has (no registry/URL yet) stated in
# the scaffolded project's own README rather than hidden.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"

mode="vendor"
positional=()
for arg in "$@"; do
  case "$arg" in
    --dep) mode="dep" ;;
    *) positional+=("$arg") ;;
  esac
done
name="${positional[0]:-}"
target="${positional[1]:-}"
if [[ -z "$name" || -z "$target" ]]; then
  echo "usage: zmp init <project-name> <target-dir> [--dep]" >&2
  exit 1
fi
if [[ -e "$target" ]]; then
  echo "error: $target already exists" >&2
  exit 1
fi

mkdir -p "$target"
cp -r "$script_dir/template/." "$target/"

if [[ "$mode" == "dep" ]]; then
  # Overlay the dependency-mode build.zig/build.zig.zon/README over the
  # base template's — core/ (the actual domain code) is identical in
  # both modes, only how the project gets ZMP's runtime/zmp-std differs.
  cp "$script_dir/template-dep-overlay/build.zig" "$target/build.zig"
  cp "$script_dir/template-dep-overlay/build.zig.zon" "$target/build.zig.zon"
  cp "$script_dir/template-dep-overlay/README.md" "$target/README.md"

  # build.zig.zon's own placeholders get resolved HERE, before the
  # generic {{PROJECT_NAME}} pass below — its `.name` must be a valid
  # Zig identifier (parsed as an enum literal), so it needs its own
  # sanitized substitution rather than the raw display name a project
  # like "my-app" would otherwise get (a hyphen there is fine in a
  # directory/README title, not in `.name = .my-app`).
  zig_name="$(echo "$name" | sed 's/[^a-zA-Z0-9_]/_/g')"
  if [[ ! "$zig_name" =~ ^[a-zA-Z_] ]]; then
    zig_name="_$zig_name"
  fi
  sed -i "s/{{PROJECT_NAME}}/$zig_name/g" "$target/build.zig.zon"

  # The `path` dependency in build.zig.zon must be relative to the
  # scaffolded project's own root — compute it here, at scaffold time,
  # from wherever the user asked ZMP to be scaffolded relative to this
  # actual ZMP checkout.
  zmp_relative_path="$(python3 -c "import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))" "$repo_root" "$(cd "$target" && pwd)")"
  sed -i "s|{{ZMP_RELATIVE_PATH}}|$zmp_relative_path|g" "$target/build.zig.zon"

  # A placeholder fingerprint, replaced below with the real value `zig
  # build` itself computes and reports — the same "let the tool compute
  # its own required id" approach used when writing the ZMP repo's own
  # build.zig.zon.
  sed -i "s/{{FINGERPRINT}}/0x1/" "$target/build.zig.zon"
  fingerprint_err="$(cd "$target" && zig build 2>&1 || true)"
  real_fingerprint="$(echo "$fingerprint_err" | grep -oP 'use this value: \K0x[0-9a-fA-F]+' || true)"
  if [[ -n "$real_fingerprint" ]]; then
    sed -i "s/0x1,/${real_fingerprint},/" "$target/build.zig.zon"
  fi
fi

# {{PROJECT_NAME}} -> the given (raw, unsanitized) name, in every
# remaining scaffolded file that has it (README titles, etc.) — anything
# build.zig.zon-specific was already resolved above with its own,
# identifier-safe substitution.
if grep -rl '{{PROJECT_NAME}}' "$target" > /dev/null 2>&1; then
  grep -rl '{{PROJECT_NAME}}' "$target" | while read -r f; do
    sed -i "s/{{PROJECT_NAME}}/$name/g" "$f"
  done
fi

if [[ "$mode" == "vendor" ]]; then
  # Vendor the runtime, zmp-std, and genabi as they exist right now — a
  # real package-manager-backed `zmp` would pin a version instead of
  # copying source; see build.zig's top comment in the scaffolded project
  # (or use `zmp init --dep` for that mode instead).
  mkdir -p "$target/vendor/zmp/runtime" "$target/vendor/zmp/zmp-std" "$target/vendor/zmp/tools/genabi"
  cp -r "$repo_root/runtime/." "$target/vendor/zmp/runtime/"
  cp -r "$repo_root/zmp-std/." "$target/vendor/zmp/zmp-std/"
  cp "$repo_root/tools/genabi/main.zig" "$target/vendor/zmp/tools/genabi/main.zig"
  cp "$repo_root/tools/genabi/abihash.zig" "$target/vendor/zmp/tools/genabi/abihash.zig"
  cp "$repo_root/tools/genabi/paramnames.zig" "$target/vendor/zmp/tools/genabi/paramnames.zig"
  # zmp.db links the vendored SQLite amalgamation on has_db targets —
  # the scaffolded build.zig's attachSqlite mirrors the ZMP repo's own.
  mkdir -p "$target/vendor/zmp/vendor/sqlite"
  cp "$repo_root/vendor/sqlite/sqlite3.c" "$target/vendor/zmp/vendor/sqlite/sqlite3.c"
  cp "$repo_root/vendor/sqlite/README.md" "$target/vendor/zmp/vendor/sqlite/README.md"
fi

echo "scaffolded $name at $target"
if [[ "$mode" == "dep" ]]; then
  echo "mode: dependency (build.zig.zon path dependency on $repo_root)"
fi
echo "next: cd $target && zig build test"
