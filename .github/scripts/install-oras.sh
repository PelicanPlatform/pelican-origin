#!/bin/bash
# Installs ORAS from its release, checked against a pinned checksum, so the
# workflows need no third-party action for it.
set -euo pipefail

version=1.3.0
sha256=6cdc692f929100feb08aa8de584d02f7bcc30ec7d88bc2adc2054d782db57c64  # linux_amd64

dir="${RUNNER_TEMP}/oras"
mkdir -p "${dir}"
curl -sSfL -o "${dir}/oras.tar.gz" \
  "https://github.com/oras-project/oras/releases/download/v${version}/oras_${version}_linux_amd64.tar.gz"
echo "${sha256}  ${dir}/oras.tar.gz" | sha256sum --check --quiet
tar -xzf "${dir}/oras.tar.gz" -C "${dir}" oras
echo "${dir}" >> "${GITHUB_PATH}"
