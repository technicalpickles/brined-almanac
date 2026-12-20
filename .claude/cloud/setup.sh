#!/usr/bin/env bash
# Prepares a Claude Code cloud session to work in this repo: the tools
# mise.toml pins. The Steading cloud environment's setup script runs this in a
# fresh microVM. Safe to rerun.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Stand alone: bootstrap mise when nothing else (the dotfiles install, say) has.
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

# Neither this install nor any later mise command in the session may rewrite the
# committed mise.lock (mise adds platform notes to it), so turn that off for good.
mise settings set lockfile false
mise trust --quiet
mise install
