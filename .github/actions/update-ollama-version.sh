#!/usr/bin/env bash
set -euo pipefail

# Check for new Ollama releases, prefetch source hash, and update .nix + flake.nix files.
# Also updates the llama.cpp pin (passthru.llamaCppVersion / llamaCppSrc) to the
# LLAMA_CPP_VERSION of the new release, because nixpkgs' ollama postPatch fails on a
# mismatch. Creates a PR with the version bump. vendorHash is set to a placeholder —
# the user must build locally (CUDA required) to get the correct hash.
#
# Usage: update-ollama-version.sh
# Environment: GH_TOKEN (required)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NIX_FILE="$REPO_ROOT/.flox/pkgs/ollama-cuda.nix"
FLAKE_FILE="$REPO_ROOT/flake.nix"

output_var="${GITHUB_OUTPUT:-/dev/stdout}"

# Get current version from the .nix file
current_version=$(grep -oP 'version = "\K[^"]+' "$NIX_FILE" | head -1)
echo "Current version: $current_version"

# Get latest release from GitHub
latest_tag=$(gh api repos/ollama/ollama/releases/latest --jq '.tag_name')
latest_version="${latest_tag#v}"
echo "Latest version:  $latest_version"

if [ "$current_version" = "$latest_version" ]; then
  echo "Already up to date."
  echo "updated=false" >>"$output_var"
  exit 0
fi

echo "Update available: $current_version -> $latest_version"

# Both files must carry the llama.cpp pin. Check before changing anything, so a
# missing pin does not leave the files half-updated.
for file in "$NIX_FILE" "$FLAKE_FILE"; do
  if ! grep -q 'llamaCppVersion = "' "$file" || ! grep -q 'llamaCppSrc = ' "$file"; then
    echo "ERROR: $(basename "$file") has no passthru llamaCppVersion/llamaCppSrc pin." >&2
    echo "nixpkgs' ollama postPatch fails unless passthru.llamaCppVersion matches LLAMA_CPP_VERSION." >&2
    exit 1
  fi
done

# Prefetch source hash. --print-path also gives the unpacked store path, which is
# where LLAMA_CPP_VERSION is read from.
echo "Prefetching source for v${latest_version}..."
src_prefetch=$(nix-prefetch-url --unpack --print-path \
  "https://github.com/ollama/ollama/archive/refs/tags/v${latest_version}.tar.gz" 2>/dev/null)
src_hash=$(nix --extra-experimental-features nix-command hash convert --hash-algo sha256 --to sri \
  "$(sed -n 1p <<<"$src_prefetch")")
src_path=$(sed -n 2p <<<"$src_prefetch")
echo "Source hash: $src_hash"

# llama.cpp version pinned by this Ollama release
if [ ! -f "$src_path/LLAMA_CPP_VERSION" ]; then
  echo "ERROR: v${latest_version} has no LLAMA_CPP_VERSION file; cannot update the llama.cpp pin." >&2
  exit 1
fi
llama_cpp_version=$(tr -d '[:space:]' <"$src_path/LLAMA_CPP_VERSION")
if [[ ! "$llama_cpp_version" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "ERROR: unexpected LLAMA_CPP_VERSION content: '$llama_cpp_version'" >&2
  exit 1
fi
echo "llama.cpp version: $llama_cpp_version"

echo "Prefetching llama.cpp ${llama_cpp_version}..."
llama_cpp_hash=$(nix --extra-experimental-features nix-command hash convert --hash-algo sha256 --to sri \
  "$(nix-prefetch-url --unpack "https://github.com/ggml-org/llama.cpp/archive/refs/tags/${llama_cpp_version}.tar.gz" 2>/dev/null)")
echo "llama.cpp hash: $llama_cpp_hash"

# Update both files
for file in "$NIX_FILE" "$FLAKE_FILE"; do
  echo "Updating $(basename "$file")..."

  # Update version (first occurrence only)
  sed -i "0,/version = \"[^\"]*\"/{s/version = \"[^\"]*\"/version = \"$latest_version\"/}" "$file"

  # Update rev
  sed -i "s|rev = \"v[^\"]*\"|rev = \"v$latest_version\"|" "$file"

  # Update source hash (the sha256 inside fetchFromGitHub block)
  sed -i "/fetchFromGitHub/,/};/{
    s|sha256 = \"sha256-[^\"]*\"|sha256 = \"$src_hash\"|
  }" "$file"

  # Set vendorHash to placeholder — must be fixed by local build
  sed -i "s|vendorHash = \"sha256-[^\"]*\"|vendorHash = \"sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\"|" "$file"

  # Update llama.cpp pin: version, and the hash inside the llamaCppSrc block.
  # llamaCppSrc uses `hash =`, so the `sha256 =` source-hash sed above skips it.
  sed -i "s|llamaCppVersion = \"[^\"]*\"|llamaCppVersion = \"$llama_cpp_version\"|" "$file"
  sed -i "/llamaCppSrc = /,/};/{
    s|hash = \"sha256-[^\"]*\"|hash = \"$llama_cpp_hash\"|
  }" "$file"

  if ! grep -qF "llamaCppVersion = \"$llama_cpp_version\"" "$file" ||
    ! grep -qF "hash = \"$llama_cpp_hash\"" "$file"; then
    echo "ERROR: failed to update the llama.cpp pin in $(basename "$file")" >&2
    exit 1
  fi
done

# Also update the existing update-ollama.sh script if it has a hardcoded version
if [ -f "$REPO_ROOT/update-ollama.sh" ]; then
  echo "update-ollama.sh left as-is (queries GitHub dynamically)"
fi

echo
echo "=== Updated to v${latest_version} (llama.cpp ${llama_cpp_version}) ==="
echo "NOTE: vendorHash is a PLACEHOLDER. You must build locally to get the correct hash:"
echo "  flox build ollama-cuda 2>&1 | grep 'got:'"
echo "  # Then update vendorHash in both files"

echo "updated=true" >>"$output_var"
echo "current_version=$current_version" >>"$output_var"
echo "new_version=$latest_version" >>"$output_var"
