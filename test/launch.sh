#!/bin/bash
# Launcher script for braid-fuzz testing.
# Usage: braid-fuzz ./test/launch.sh simpleton
PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)"
exec nvim --headless --cmd "set rtp+=$PLUGIN_DIR" -l "$PLUGIN_DIR/test/controller.lua"
