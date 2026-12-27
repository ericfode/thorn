#!/usr/bin/env bash
# Build a separate application, not a test linked to the Thorn CLI.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/library.XXXXXXXX")
trap 'find "$tmp" -type d -exec chmod u+w {} +; rm -rf "$tmp"' EXIT
./build.sh --library "$tmp/thorn"
# Run the compiler from a copy: Blood rewrites permissions in its own std-store.
compiler=$(realpath "$(command -v "$(<"$tmp/thorn/BLOOD")")")
toolchain=$(dirname "$compiler")
if [[ ${toolchain##*/} == bin ]]; then toolchain=$(dirname "$toolchain"); fi
cp -a "$toolchain" "$tmp/blood"
BLOOD="$tmp/blood/${compiler#"$toolchain/"}"
export BLOOD
repo=$PWD
cp examples/embed/workspace.blood "$tmp/"
cp -R tests/embedding "$tmp/app"
cp tests/source-digest.blood "$tmp/thorn/src/"
cd "$tmp"
./thorn/build-app embedding.main consumer
source "$repo/tests/lib.sh"
hello_registry data/registry
mkdir -p data/mirror/{custom,.index}
echo '{"versions":["2.0.0"]}' > data/mirror/.index/custom.json
echo 'export default thorn.build({name:"custom",script:"true"})' > data/mirror/custom/default.js
git -C data/mirror init -q
git -C data/mirror add .
git -C data/mirror -c user.name=test -c user.email=test@example.org commit -qm initial
cat >data/launch.js <<'JS'
const hello = thorn.import("hello")
export default thorn.build({
  name:"launch", tools:[hello],
  script:`mkdir "$out/bin"
    cp "$(command -v hello)" "$out/bin/greet"`
})
JS
echo 'const hello = thorn.import("hello")
export default hello' >data/project.js
echo 'export default thorn.build({
  name: "bad", script: "echo build diagnostic >&2; exit 7"
})' >data/bad.js
echo 'export default thorn.build({name: "dead", script: "true"})' >data/dead.js
cat >data/pair.js <<'JS'
function task(name) {
  return thorn.build({name, script: 'date +%s > "$out/interval"; sleep 3; date +%s >> "$out/interval"'})
}
export default [task("left"), task("right")]
JS
mkdir -p data/check-source/{.cache-local,nested}
printf 'check result\n' >data/check-source/nested/payload
printf 'ignored\n' >data/check-source/.cache-local/junk
printf 'ignored\n' >data/check-source/nested/scratch.tmp
cat >data/checks.js <<'JS'
const source = {path: "./check-source", exclude: [".cache-local", "*.tmp"]}
const input = thorn.build({
  name: "check-input",
  source,
  script: 'test ! -e .cache-local && test ! -e nested/scratch.tmp && cat nested/payload > "$out/value"'
})
const unit = thorn.check({
  name: "unit",
  source,
  inputs: [input],
  env: {VALUE: input.path("value")},
  script: 'test ! -e .cache-local && test ! -e nested/scratch.tmp && test -f nested/payload && cat "$VALUE"'
})
export default {input, checks: [unit]}
JS
if [[ $(uname -s) == Linux ]]; then cpus=$(nproc); else cpus=$(getconf _NPROCESSORS_ONLN); fi
expectation=serial
if (( cpus >= 2 )); then expectation=overlap; fi
# No Thorn in PATH, no HOME, and deliberately wrong CLI configuration.
env -i PATH=/empty THORN_HOME=invalid THORN_CORES=99 THORN_LOCAL_JOBS=invalid THORN_REGISTRY=/missing \
  THORN_PEERS_CONFIG=/missing THORN_PEERS=unknown \
  ./consumer exercise "$tmp/data" "$tmp/consumer" "$expectation" >out 2>events || { cat events; exit 1; }
pid=$(sed -n 's/^host //p' out)
[[ -n $pid ]]
printf 'started:%s '$pid'\n' hello dead bad launch >expected
head -4 events | cmp - expected
printf 'started:%s '$pid'\n' left right >expected
sed -n '5,6p' events | sort | cmp - expected
printf 'started:%s %s\n' loopback:hello "$pid" check-input "$pid" unit "$pid" unit "$pid" >expected
tail -n +7 events | cmp - expected
[[ $("$tmp/data/bin/hello") == hello ]]
# Hosts reach the engine only through open().
mkdir sealed
sed 's/name: "embedding"/name: "sealed"/; s/embedding.main/sealed.main/' app/package.blood > sealed/package.blood
cat >sealed/main.blood <<'BLOOD'
namespace sealed;
fn main() -> u8 {
    let e = thorn.Engine { options: thorn.Options { home: "relative", cores: 99 } }
    0u8
}
BLOOD
sed -i.bak 's|"app"|"app", "sealed"|' workspace.blood
if ./thorn/build-app sealed.main sealed >sealed.log 2>&1; then echo "Engine built outside open()"; exit 1; fi
grep -q 'priv struct literal' sealed.log || { cat sealed.log; exit 1; }
mv workspace.blood.bak workspace.blood
rm -rf sealed
# LIBRARY.md's example host builds against the same SDK; tests/embed-example.sh runs it.
rm -rf app
cp -R "$repo/examples/embed/app" app
./thorn/build-app demo.main demo
echo "standalone Blood host, leases, local sandbox $expectation, source digest, checks, and peer passed"
