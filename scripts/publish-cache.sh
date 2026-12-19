#!/usr/bin/env bash
# Run only on a reviewed main revision. Never replace an already published archive.
set -euo pipefail
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cache="$work/cache"
assets="$work/assets"
mkdir "$assets"
printf '%s\n' "$NIX_SIGNING_KEY" > "$work/key"
unset NIX_SIGNING_KEY
public=$(nix key convert-secret-to-public < "$work/key")
[[ "$public" == "$(cat cache-public-key)" ]] || { echo 'Unexpected cache key' >&2; exit 1; }
root=$1
url="https://github.com/$GITHUB_REPOSITORY/releases/download/nix-cache"

# Nix requires a complete closure when writing a file cache. Keep the signed
# NixOS dependencies on cache.nixos.org rather than republishing them here.
nix path-info --json --json-format 1 -r "$root" | jq -r '
  to_entries[] | select(any(.value.signatures[]?; startswith("cache.nixos.org-1:")) | not) | .key
' > "$work/paths"
nix copy --to "file://$cache?compression=zstd&secret-key=$work/key" "$root"
rm "$work/key"
cp "$cache/nix-cache-info" "$assets/"
echo 'Priority: 60' >> "$assets/nix-cache-info"
while read -r path; do
  hash=${path#/nix/store/}
  meta="${hash%%-*}.narinfo"
  archive=$(sed -n 's|^URL: nar/||p' "$cache/$meta")
  # Release assets live in a single directory. URL is not part of the signed
  # fingerprint; verify both signatures and downloaded contents after upload.
  ln -f "$cache/nar/$archive" "$assets/$archive"
  sed 's|^URL: nar/|URL: |' "$cache/$meta" > "$assets/$meta"
done < "$work/paths"

if ! gh release view nix-cache >/dev/null 2>&1; then
  gh release create nix-cache --target "$GITHUB_SHA" --latest=false \
    --title 'Signed Nix binary cache' --notes 'Use the Nix substituter and public key in the README. Assets are content-addressed archives and signed metadata for reviewed main builds.'
fi
gh release view nix-cache --json assets --jq '.assets[].name' > "$work/existing"
upload() {
  local pending=() file
  for file in "$@"; do
    if ! grep -Fxq "${file##*/}" "$work/existing"; then pending+=("$file"); fi
  done
  if (( ${#pending[@]} )); then gh release upload nix-cache "${pending[@]}"; fi
}
# Never advertise store objects until their bytes are available.
upload "$assets/nix-cache-info" "$assets"/*.nar.*
upload "$assets"/*.narinfo
mapfile -t paths < "$work/paths"
nix store verify --store "$url" --trusted-public-keys "$public" --sigs-needed 1 "${paths[@]}"
