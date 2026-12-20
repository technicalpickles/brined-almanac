#!/usr/bin/env bash
# Prepares a Claude Code cloud session to work in this repo: the tools
# mise.toml pins. The Steading cloud environment's setup script runs this in a
# fresh microVM. Safe to rerun.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Installing must not rewrite the committed mise.lock (mise adds platform notes to it).
export MISE_LOCKFILE=false
mise trust --quiet
mise install
