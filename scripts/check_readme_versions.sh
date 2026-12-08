#!/usr/bin/env bash
# The README's engram section names the versions Formula/engram.rb installs
# (engram and its two shards), and no other three-part version. The shards-alpha
# section is left out: its migration steps stay at the Minecart release they were
# checked with.
set -euo pipefail
cd "$(dirname "$0")/.."

formula_versions="$(sed -nE 's|^ +url ".*/archive/refs/tags/v(.+)\.tar\.gz"|\1|p' Formula/engram.rb | sort -u)"
readme_versions="$(sed -n '/^### engram$/,/^### shards-alpha/p' README.md |
  grep -oE '[0-9]+(\.[0-9]+){2,}(-[a-z]+[.-]?[0-9]+)*' | sort -u)"

if [ -z "$formula_versions" ] || [ "$readme_versions" != "$formula_versions" ]; then
  echo "README.md's engram section names these versions:" $readme_versions >&2
  echo "Formula/engram.rb installs these:" $formula_versions >&2
  exit 1
fi
echo "README.md's engram section agrees with Formula/engram.rb:" $formula_versions
