#!/usr/bin/env bash
# Prepares a Claude Code cloud session to work in this repo: the tools
# mise.toml pins. A cloud environment's setup script runs this in a
# fresh microVM. Safe to rerun.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Bootstrap mise when the machine lacks it.
export PATH="$HOME/.local/bin:$PATH"
if ! command -v mise > /dev/null; then
  installer="$(mktemp)"
  curl -fsSL https://mise.run -o "$installer"
  (
    export MISE_VERSION=v2026.12.13 MISE_INSTALL_FROM_GITHUB=1
    sh "$installer"
  )
  rm -f "$installer"
fi

mise trust --quiet
mise install
