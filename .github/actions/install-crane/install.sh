#!/usr/bin/env bash
set -euo pipefail

# Required environment variables:
#   CRANE_VERSION, SHA256_AMD64, SHA256_ARM64, RUNNER_TEMP, GITHUB_PATH

os=$(uname -s)
if [[ "$os" != "Linux" ]]; then
  echo "::error::install-crane only supports Linux runners (detected: ${os})" >&2
  exit 1
fi

machine=$(uname -m)
case "$machine" in
  x86_64)
    arch="x86_64"
    expected_sha256="$SHA256_AMD64"
    ;;
  aarch64|arm64)
    arch="arm64"
    expected_sha256="$SHA256_ARM64"
    ;;
  *)
    echo "::error::Unsupported Linux architecture for crane: ${machine}" >&2
    exit 1
    ;;
esac

if [[ ! "$expected_sha256" =~ ^[0-9a-f]{64}$ ]]; then
  echo "::error::Invalid SHA-256 checksum provided for ${arch}: '${expected_sha256}'" >&2
  exit 1
fi

tarball="go-containerregistry_Linux_${arch}.tar.gz"
url="https://github.com/google/go-containerregistry/releases/download/${CRANE_VERSION}/${tarball}"
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT

echo "Downloading ${url}..."
curl -fsSL -o "${work_dir}/${tarball}" "$url"

echo "${expected_sha256}  ${work_dir}/${tarball}" | sha256sum -c -

install_dir="${RUNNER_TEMP}/crane/bin"
mkdir -p "$install_dir"
tar -xzf "${work_dir}/${tarball}" -C "$install_dir" crane
chmod +x "${install_dir}/crane"

echo "$install_dir" >> "$GITHUB_PATH"
