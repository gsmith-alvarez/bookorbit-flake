#!/usr/bin/env bash
# Run only on a reviewed main revision. Never replace an already published archive.
set -euo pipefail
umask 077
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)
keep="${CACHE_KEEP_GENERATIONS:-5}"
if [[ ! "$keep" =~ ^[1-9][0-9]*$ ]]; then
  echo "CACHE_KEEP_GENERATIONS must be a positive integer, got: $keep" >&2
  exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cache="$work/cache"
assets="$work/assets"
mkdir "$assets"
printf '%s\n' "$NIX_SIGNING_KEY" > "$work/key"
unset NIX_SIGNING_KEY
public=$(nix key convert-secret-to-public < "$work/key")
[[ "$public" == "$(cat "$repo_root/cache-public-key")" ]] || { echo 'Unexpected cache key' >&2; exit 1; }
root=$1
url="https://github.com/$GITHUB_REPOSITORY/releases/download/nix-cache"

# Nix requires a complete closure when writing a file cache. Keep the signed
# NixOS dependencies on cache.nixos.org rather than republishing them here.
nix path-info --json --json-format 1 -r "$root" | jq -r '
  to_entries[] | select(any(.value.signatures[]?; startswith("cache.nixos.org-1:")) | not) | .key
' > "$work/paths"
mapfile -t paths < "$work/paths"
if (( ${#paths[@]} == 0 )); then
  echo 'No local store paths to publish' >&2
  exit 1
fi
nix copy --to "file://$cache?compression=zstd&secret-key=$work/key" "$root"
rm "$work/key"
cp "$cache/nix-cache-info" "$assets/"
echo 'Priority: 60' >> "$assets/nix-cache-info"
: > "$work/current-assets"
while read -r path; do
  hash=${path#/nix/store/}
  meta="${hash%%-*}.narinfo"
  archive=$(sed -n 's|^URL: nar/||p' "$cache/$meta")
  if [[ -z "$archive" || "$archive" == */* ]]; then
    echo "Unexpected archive URL in $meta: $archive" >&2
    exit 1
  fi
  # Release assets live in a single directory. URL is not part of the signed
  # fingerprint; verify both signatures and downloaded contents after upload.
  ln -f "$cache/nar/$archive" "$assets/$archive"
  sed 's|^URL: nar/|URL: |' "$cache/$meta" > "$assets/$meta"
  printf '%s\n%s\n' "$archive" "$meta" >> "$work/current-assets"
done < "$work/paths"

if ! gh release view nix-cache >/dev/null 2>&1; then
  gh release create nix-cache --target "$GITHUB_SHA" --latest=false \
    --title 'Signed Nix binary cache' --notes 'Use the Nix substituter and public key in the README. Assets are content-addressed archives and signed metadata for reviewed main builds.'
fi
gh release view nix-cache --json assets --jq '.assets[].name' > "$work/existing"
prior_args=()
if grep -Fxq 'cache-generations.json' "$work/existing"; then
  gh release download nix-cache --pattern cache-generations.json --output "$work/prior-manifest.json"
  prior_args=(--prior-manifest "$work/prior-manifest.json")
fi
upload() {
  local pending=() file
  for file in "$@"; do
    if ! grep -Fxq "${file##*/}" "$work/existing"; then pending+=("$file"); fi
  done
  if (( ${#pending[@]} )); then gh release upload nix-cache "${pending[@]}"; fi
}
shopt -s nullglob
nar_archives=("$assets"/*.nar.*)
narinfos=("$assets"/*.narinfo)
shopt -u nullglob

# 1. Upload new .nar.* archives before advertising them.
upload "${nar_archives[@]}"
# 2. Upload new .narinfo files and nix-cache-info.
upload "${narinfos[@]}" "$assets/nix-cache-info"
# 3. Verify signed substitutes with a clean cache so pre-upload 404s never stick.
mkdir -p "$work/verify-cache"
XDG_CACHE_HOME="$work/verify-cache" nix store verify \
  --option narinfo-cache-negative-ttl 0 \
  --store "$url" --trusted-public-keys "$public" --sigs-needed 1 "${paths[@]}"
# 4. Update cache-generations.json and compute safe deletion order.
python3 "$script_dir/cache_retention.py" \
  "${prior_args[@]}" \
  --existing "$work/existing" \
  --paths "$work/paths" \
  --current-assets "$work/current-assets" \
  --sha "$GITHUB_SHA" \
  --keep "$keep" \
  --out-manifest "$work/cache-generations.json" \
  --out-delete "$work/delete-list.txt"
# 5. Publish updated cache-generations.json before pruning old assets.
gh release upload nix-cache "$work/cache-generations.json" --clobber
# 6. Delete only unreferenced .narinfo assets first, then unreferenced .nar.* assets.
while IFS= read -r asset; do
  [[ -n "$asset" ]] || continue
  gh release delete-asset nix-cache "$asset" --yes
done < "$work/delete-list.txt"
