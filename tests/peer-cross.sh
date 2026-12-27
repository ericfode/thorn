#!/usr/bin/env bash
# Linux AMD64 -> Darwin -> Linux acceptance. THORN_CROSS_PEER can name an
# SSH config host (or user@host) with a shell and the Phase B Thorn on PATH.
# THORN_CROSS_IR can point at freshly emitted Linux CLI IR from this checkout.
set -euo pipefail
cd "$(dirname "$0")/.."

[[ $(uname -sm) == 'Darwin arm64' ]] || {
  echo 'skip: the cross-platform coordinator needs a Darwin arm64 host'
  exit 77
}

peer=${THORN_CROSS_PEER:-}
saved_ir=${THORN_CROSS_IR:-}
source tests/lib.sh
thorn=${THORN_BIN:-"$PWD/thorn"}
base=debian:bookworm-slim
docker=
if [[ -z $peer ]]; then
  docker=$(command -v docker || true)
  # A first run can print image download progress to stderr.
  if [[ -z $docker ]] || ! linux_arch=$("$docker" run --rm --platform linux/amd64 --network none "$base" uname -sm) ||
    [[ $linux_arch != 'Linux x86_64' ]]; then
    echo 'skip: Docker cannot run linux/amd64 and THORN_CROSS_PEER is unset'
    [[ -z ${linux_arch:-} ]] || printf '%s\n' "$linux_arch" >&2
    exit 77
  fi
elif [[ ! $peer =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.@-]*$ ]]; then
  echo 'THORN_CROSS_PEER must be an SSH host alias or user@host' >&2
  exit 1
fi

fail() { printf 'peer cross: %s\n' "$*" >&2; exit 1; }
[[ -x $thorn ]] || fail 'build the Darwin Thorn CLI first'
mkdir -p .cache
tmp=$(mktemp -d "$PWD/.cache/peer-cross.XXXXXXXX")
container=
linux_root=
ssh_opts=(-T -o BatchMode=yes -o StrictHostKeyChecking=yes -o ClearAllForwardings=yes -o ForwardAgent=no -o ForwardX11=no)

linux() {
  if [[ -n $peer ]]; then
    ssh "${ssh_opts[@]}" "$peer" "$@"
  else
    "$docker" exec -i "$container" "$@"
  fi
}

cleanup() {
  if [[ -n $container ]]; then
    "$docker" rm -f "$container" >/dev/null 2>&1 || true
  elif [[ $linux_root =~ ^/tmp/thorn-cross\.[a-zA-Z0-9]{8}$ ]]; then
    linux sh -s -- "$linux_root" <<'SH' || true
chmod -R u+w "$1"
rm -rf -- "$1"
SH
  fi
  chmod -R u+w "$tmp"
  rm -rf -- "$tmp"
}
trap cleanup EXIT

if [[ -z $peer ]]; then
  # Generate the Linux objects on Darwin, then link with the pinned Linux
  # libraries in Docker. This keeps compiler work off the emulated CPU.
  context=$tmp/docker
  ir=$tmp/ir
  mkdir -p "$context/scripts" "$context/objects"
  cp scripts/{native,native.lock,link,stage_install} "$context/scripts/"
  cp -R native VERSION src/prelude.js "$context/"
  if [[ -n $saved_ir ]]; then
    ir=$saved_ir
  else
    source scripts/blood
    "$blood" build thorn_cli.main --target x86_64-unknown-linux-gnu --emit-ir -o "$ir"
  fi
  manifest=$ir/MANIFEST.txt
  grep -qx 'entry: thorn_cli.main' "$manifest"
  grep -qx 'target: x86_64-unknown-linux-gnu' "$manifest"
  if grep -q '^native-src:' "$manifest"; then fail 'the Linux CLI IR unexpectedly includes native source files'; fi
  cflags=$(sed -n 's/^cflags: //p' "$manifest" | sed 's/-O3 /-O1 /')
  cc=$(command -v clang)
  sed -n 's/^\([0-9][0-9][0-9][0-9]-[^ ]*\.ll\) [0-9].*/\1/p' "$manifest" |
    xargs -n1 -P "$(sysctl -n hw.ncpu)" sh -c 'set -f; exec "$1" $2 -c "$3/$5" -o "$4/$5.o"' \
      clang "$cc" "$cflags" "$ir" "$context/objects"
  commit=$(git rev-parse HEAD)
  [[ -z $(git status --porcelain) ]] || commit+=-dirty

  cat > "$context/link-linux.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p runtime/{bin,registry/.index}
install -m644 prelude.js runtime/
install -m755 scripts/stage_install runtime/bin/
cp .cache/native/bin/bash-static runtime/bin/bash
cp .cache/native/bin/busybox runtime/bin/busybox
ln -s bash runtime/bin/sh
for tool in awk basename cat chmod chown cmp cp cut date dd diff dirname echo env expr false find grep gzip head id ln ls mkdir mktemp mv od printf pwd readlink realpath rm rmdir sed seq sha256sum sleep sort tail tar tee test touch tr true uname uniq wc which xargs; do
  ln -s busybox "runtime/bin/$tool"
done
cat .cache/native/usr/share/ca-certificates/mozilla/*.crt > runtime/ca.pem
echo '{}' > runtime/registry/.index/node.json
tar -C runtime --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 -cf - . | gzip -n -9 > .cache/runtime.tgz
export THORN_BUILD=$PWD THORN_CC=/usr/bin/clang-19 THORN_LIB=$PWD/.cache/native/usr/lib/x86_64-linux-gnu
assets=$(sha256sum .cache/runtime.tgz | cut -d' ' -f1)
"$THORN_CC" -std=gnu11 -Os -ffunction-sections -fdata-sections \
  -I.cache/native/usr/include -I.cache/native/usr/include/x86_64-linux-gnu \
  -I.cache/libarchive-3.8.2/libarchive -I.cache/curl-8.17.0/include -I.cache/libgit2-1.9.2/include \
  -DTHORN_CLI -DTHORN_VERSION=\""$(cat VERSION)"\" -DTHORN_COMMIT=\""$THORN_COMMIT"\" -DTHORN_ASSETS=\""$assets"\" \
  -c native/host.c -o .cache/host.o
"$THORN_CC" -c native/assets.S -o .cache/assets.o
scripts/link -o thorn objects/*.o -lm
SH

  "$docker" build --platform linux/amd64 --iidfile "$tmp/image" \
    --build-arg "BASE=$base" --build-arg "THORN_COMMIT=$commit" \
    -f - "$context" <<'DOCKER'
ARG BASE=debian:bookworm-slim
FROM ${BASE} AS build
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
    binutils build-essential ca-certificates clang-19 cmake curl git jq libarchive-tools lld-19 ninja-build \
    && ln -s /usr/bin/clang-19 /usr/local/bin/clang \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /thorn
COPY scripts/native scripts/native.lock scripts/
RUN scripts/native
COPY . ./
ARG THORN_COMMIT
RUN bash link-linux.sh
FROM ${BASE}
COPY --from=build /thorn/thorn /usr/local/bin/thorn
DOCKER
  container=$("$docker" run --rm -d --platform linux/amd64 --network none "$(cat "$tmp/image")" sleep infinity)
fi

[[ $(linux uname -sm) == 'Linux x86_64' ]] || fail 'peer must run Linux AMD64'
linux_thorn=$(linux sh -s <<'SH'
command -v thorn
SH
)
[[ $linux_thorn =~ ^/[a-zA-Z0-9_./-]+$ ]] || fail 'peer needs an absolute Thorn executable on PATH'
linux_root=$(linux mktemp -d /tmp/thorn-cross.XXXXXXXX)
[[ $linux_root =~ ^/tmp/thorn-cross\.[a-zA-Z0-9]{8}$ ]] || fail 'invalid Linux test directory'

# Isolate the server, the Darwin client, and the Linux consumer. The server
# only accepts uploaded or cached source, and the consumer starts empty.
linux_env=(env -i "HOME=$linux_root" PATH=/usr/local/bin:/usr/bin:/bin THORN_OFFLINE=1 THORN_CACHE=0)
server=("${linux_env[@]}" "THORN_HOME=$linux_root/builder" "$linux_thorn" serve)
if [[ -n $peer ]]; then
  jq -n --arg dest "$peer" --args '$ARGS.positional as $cmd | {ssh: {destination: $dest, command: $cmd}}' -- \
    "${server[@]}" > "$tmp/endpoint.json"
else
  # The transport starts with only its configured environment. Keep access
  # to the caller's Docker context for this local executable.
  docker_env=()
  for key in HOME PATH DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG DOCKER_TLS_VERIFY DOCKER_CERT_PATH; do
    if [[ -n ${!key:-} ]]; then docker_env+=("$key=${!key}"); fi
  done
  jq -n --args '$ARGS.positional' -- "${docker_env[@]}" > "$tmp/docker-env.json"
  jq -n --arg program "$docker" --slurpfile env "$tmp/docker-env.json" --args \
    '{process: {program: $program, args: $ARGS.positional, env: $env[0]}}' -- \
    exec -i "$container" "${server[@]}" > "$tmp/endpoint.json"
fi
jq '{version: 1, peers: [. + {name: "cross", platform: "linux-amd64", allow_private: true}]}' \
  "$tmp/endpoint.json" > "$tmp/peers.json"

darwin_home=$tmp/darwin
mkdir -p "$tmp/home" "$tmp/project" "$darwin_home/sources"
mac() {
  HOME="$tmp/home" THORN_HOME="$darwin_home" THORN_CACHE=0 THORN_PEERS_CONFIG="$tmp/peers.json" "$thorn" "$@"
}

# Archive a real executable from the peer and compose it there without
# Docker privileges or downloads inside Thorn's build sandbox.
linux sh -s -- "$linux_root" > "$tmp/tool.tar" <<'SH'
set -eu
mkdir -p "$1/fixture/bin"
cp /bin/echo "$1/fixture/bin/thorn-cross-probe"
tar -C "$1" -cf - fixture
SH
sum=$(shasum -a 256 "$tmp/tool.tar" | cut -d' ' -f1)
mv "$tmp/tool.tar" "$darwin_home/sources/$sum"
cat > "$tmp/project/linux.js" <<JS
const tool = thorn.unpack({
  name: "cross-tool",
  archives: [{url: "https://example.invalid/thorn-cross.tar", sha256: "$sum"}],
})
export default thorn.compose({"bin/thorn-cross-probe": tool.path("bin/thorn-cross-probe")})
JS
cat > "$tmp/project/foreign.js" <<'JS'
export default thorn.import("./linux.js", {platform: "linux-amd64"})
JS

mac peers probe cross --json | jq -e '.protocol == 1 and .builder.platform == "linux-amd64"' >/dev/null
mac build --platform linux-amd64 --peer cross --json "$tmp/project/linux.js" > "$tmp/built.json"
jq -e '.built == 2 and .reused == 0' "$tmp/built.json" >/dev/null
out=$(jq -er '.roots[0].path' "$tmp/built.json")
record=$(dirname "$(dirname "$out")")
id=$(basename "$record")
[[ $id =~ ^[a-f0-9]{64}-layout$ ]] || fail 'invalid composed record ID'
[[ $(find "$darwin_home/store" -name canonical-only | wc -l) -eq 2 ]] || fail 'Darwin did not keep both records canonical-only'
[[ $(od -An -tx1 -N4 "$out/bin/thorn-cross-probe" | tr -d ' \n') == 7f454c46 ]] || fail 'Darwin output is not ELF'
linux cat "$linux_root/builder/store/$id/digest" > "$tmp/linux-digest"
cmp "$tmp/linux-digest" "$record/digest"

refuse() {
  if mac "$@" > "$tmp/refusal" 2>&1; then fail "Darwin unexpectedly accepted $1"; fi
  if ! grep -q 'cannot run layout for linux-amd64 on darwin-arm64' "$tmp/refusal" ||
    ! grep -q 'use thorn pack' "$tmp/refusal"; then
    cat "$tmp/refusal" >&2
    fail "Darwin $1 did not explain the foreign-platform refusal"
  fi
}
refuse run --no-peers "$tmp/project/foreign.js" -- thorn-cross-probe
mac lock --no-peers "$tmp/project/foreign.js" >/dev/null
refuse sync --no-peers "$tmp/project/foreign.js"
registry=$tmp/registry
mkdir -p "$registry/cross-foreign" "$registry/.index"
cp "$tmp/project/foreign.js" "$registry/cross-foreign/default.js"
cp "$tmp/project/linux.js" "$registry/cross-foreign/linux.js"
echo '{"description":"Foreign acceptance fixture","build":"binary","license":"MIT"}' > "$registry/cross-foreign/package.json"
echo '{"versions":["1.0.0"],"fixed":true}' > "$registry/.index/cross-foreign.json"
THORN_REGISTRY="$registry" refuse install --no-peers cross-foreign

# An offline coordinator can pack the full graph from verified canonical
# records. The new Linux home restores and runs the selected root from it.
index=$(THORN_OFFLINE=1 mac pack "$tmp/pack" --platform linux-amd64 --peer cross "$tmp/project/linux.js")
[[ $index =~ ^[a-f0-9]{64}$ ]] || fail 'invalid pack index digest'
jq -e --arg id "$id" '.version == 3 and .roots == [$id] and (.records | length == 2)' \
  "$tmp/pack/$index.json" >/dev/null
linux mv "$linux_root/builder" "$linux_root/finished-builder"
COPYFILE_DISABLE=1 tar --no-xattrs -C "$tmp" -cf - pack project | linux tar -C "$linux_root" -xf -
consumer=("${linux_env[@]}" "THORN_HOME=$linux_root/consumer" "$linux_thorn")
linux "${consumer[@]}" restore "$linux_root/pack" "$index" --json | jq -e '.added == 1 and .total == 1' >/dev/null
linux cat "$linux_root/consumer/store/$id/digest" | cmp "$tmp/linux-digest" -
linux test ! -e "$linux_root/consumer/store/$id/canonical-only"
result=$(linux "${consumer[@]}" run --no-peers "$linux_root/project/linux.js" -- thorn-cross-probe linux-amd64-round-trip)
[[ $result == linux-amd64-round-trip ]] || fail 'restored Linux executable did not run'
echo 'peer cross passed: Linux AMD64 -> Darwin canonical store -> fresh Linux execution'
