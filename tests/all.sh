#!/usr/bin/env bash
# Run after ./build.sh. --network adds tests that download packages or use
# the production global cache. A test that exits 77 was skipped.
set -uo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache || exit 1
test_config=$(mktemp -d "$PWD/.cache/test-config.XXXXXXXX") || exit 1
trap 'rm -rf "$test_config"' EXIT
# Some tests set their own HOME without sourcing lib.sh.
unset THORN_PEERS THORN_PEERS_CONFIG THORN_LOCAL_JOBS THORN_CORES
export XDG_CONFIG_HOME=$test_config
if [[ $(uname -s) == Darwin ]]; then
  offline=(tests/macos.sh tests/profile.sh tests/deps.sh tests/stage-install.sh tests/audit-libs.sh)
  network=(tests/macos-tools.sh)
else
  offline=(tests/cli.sh tests/catalog.sh tests/discover.sh tests/registry.sh tests/releases.sh
    tests/private.sh tests/profile.sh tests/sysroot.sh tests/deps.sh tests/stage-install.sh tests/relocation.sh tests/scheduler.sh
    tests/cores.sh tests/gc.sh tests/rpath.sh tests/audit-libs.sh tests/launch.sh tests/lock.sh tests/fetch.sh tests/import-version.sh tests/imports.sh tests/archive.sh tests/library.sh tests/upgrade.sh tests/cache-trust.sh
    "node --test tests/global-cache.mjs tests/demand.mjs tests/builder-e2e.mjs tests/builder-vm.mjs")
  network=(./smoke.sh tests/portable.sh tests/embed-example.sh tests/bun.sh tests/go.sh tests/acceptance.sh tests/global-cache.sh)
fi
tests=("${offline[@]}" tests/peers.sh tests/concurrency.sh tests/checks.sh)
[[ ${1:-} == --network ]] && tests+=("${network[@]}")
failed=0
for test in "${tests[@]}"; do
  bash -c "$test" >"$test_config/all.log" 2>&1
  case $? in
    0) echo "pass $test" ;;
    77) echo "skip $test: $(tail -1 "$test_config/all.log")" ;;
    *) echo "FAIL $test"; tail -20 "$test_config/all.log"; failed=1 ;;
  esac
done
exit $failed
