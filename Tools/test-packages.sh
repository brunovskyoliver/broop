#!/bin/zsh
# Builds and tests the Swift packages. Names limit the run: Tools/test-packages.sh WhoopStore StrandAnalytics
#
# Most suites finish in seconds in one process, where --parallel only adds a process launch per test.
# WhoopStore is the exception: a few long, independent database tests make up nearly all of its time.
set -euo pipefail
cd "${0:A:h}/../Packages"
packages=("$@")
(( $# )) || packages=(*/Package.swift(:h))
failed=()
for p in $packages; do
  echo "== $p"
  args=()
  [[ $p == WhoopStore ]] && args=(--parallel)
  (cd "$p" && swift test $args) || failed+=("$p")
done
if (( $#failed )); then
  echo "FAILED: $failed" >&2
  exit 1
fi
echo "All packages passed: $packages"
