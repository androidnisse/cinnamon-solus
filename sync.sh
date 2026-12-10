#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
git clone -q --filter=blob:none --no-checkout -b cinnamon \
  https://github.com/androidnisse/packages.git "$tmp"
git -C "$tmp" fetch -q https://github.com/getsolus/packages.git main
base=$(git -C "$tmp" merge-base HEAD FETCH_HEAD)

# only files your branch changed
files=$(git -C "$tmp" diff --name-only --diff-filter=d "$base" HEAD -- \
  'packages/*/package.yml' 'packages/*/files/*')
[ -n "$files" ] || { echo "Nothing found"; exit 1; }

rm -rf recipes
while read -r f; do
  dest="recipes/${f#packages/*/}"   # recipes/<name>/package.yml
  mkdir -p "$(dirname "$dest")"
  git -C "$tmp" show "HEAD:$f" > "$dest"
done <<< "$files"
