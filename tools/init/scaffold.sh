#!/usr/bin/env bash
# `zmp init <project-name> <target-dir>` — scaffolds a standalone ZMP
# project: the "Counter" starter domain (tools/init/template/) plus a
# vendored copy of the current runtime/zmp-std/genabi, taken at scaffold
# time. The result builds and tests on its own — no dependency on this
# repo, no package manager integration required (that's still roadmap;
# see the template's build.zig top comment).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"

name="${1:-}"
target="${2:-}"
if [[ -z "$name" || -z "$target" ]]; then
  echo "usage: zmp init <project-name> <target-dir>" >&2
  exit 1
fi
if [[ -e "$target" ]]; then
  echo "error: $target already exists" >&2
  exit 1
fi

mkdir -p "$target"
cp -r "$script_dir/template/." "$target/"

# {{PROJECT_NAME}} -> the given name, in every scaffolded file that has it.
if grep -rl '{{PROJECT_NAME}}' "$target" > /dev/null 2>&1; then
  grep -rl '{{PROJECT_NAME}}' "$target" | while read -r f; do
    sed -i "s/{{PROJECT_NAME}}/$name/g" "$f"
  done
fi

# Vendor the runtime, zmp-std, and genabi as they exist right now — a
# real package-manager-backed `zmp` would pin a version instead of
# copying source; see build.zig's top comment in the scaffolded project.
mkdir -p "$target/vendor/zmp/runtime" "$target/vendor/zmp/zmp-std" "$target/vendor/zmp/tools/genabi"
cp -r "$repo_root/runtime/." "$target/vendor/zmp/runtime/"
cp -r "$repo_root/zmp-std/." "$target/vendor/zmp/zmp-std/"
cp "$repo_root/tools/genabi/main.zig" "$target/vendor/zmp/tools/genabi/main.zig"

echo "scaffolded $name at $target"
echo "next: cd $target && zig build test"
