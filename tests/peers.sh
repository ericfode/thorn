#!/usr/bin/env bash
# Exercise THP1 over real pipes with independent client and server stores.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
case "$(uname -sm)" in
  'Darwin arm64') platform=darwin-arm64 ;;
  'Linux x86_64') platform=linux-amd64 ;;
  *) echo 'peer loopback requires Darwin arm64 or Linux x86_64'; exit 77 ;;
esac
mkdir -p .cache
work=$(mktemp -d "$PWD/.cache/peers.XXXXXXXX")
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
hello_registry "$work/registry"

python3 -I - "$work" "${THORN_BIN:-$PWD/thorn}" "$PWD/tests/peer-proxy.py" "$platform" <<'PY'
import io
import json
import struct
import subprocess
import sys
from pathlib import Path

work, thorn, proxy = (Path(arg).resolve() for arg in sys.argv[1:4])
platform = sys.argv[4]
project = work / "project"
source = project / "src"
source.mkdir(parents=True)
(work / "user").mkdir()
message = source / "message"
message.write_text("original\n")

probe = r'''thorn.build({
  name: "peer-probe",
  source: "./src",
  script: `
    echo loopback-stdout
    echo loopback-build >&2
    cat message > "$out/message"
    mkdir -p "$out/bin"
    printf '#!/bin/sh\\necho loopback-ok\\n' > "$out/bin/peer-probe"
    chmod +x "$out/bin/peer-probe"
  `,
})'''
(project / "hello.js").write_text(f"export default {probe}\n")
(project / "compose.js").write_text(
    f'const probe = {probe}\nexport default thorn.compose({{copied: probe.path("message")}})\n'
)
(project / "network.js").write_text('''export default thorn.build({
  name: "network-probe",
  network: true,
  script: 'echo network-permitted > "$out/message"',
})
''')


def environment(home):
    return {
        "HOME": str(work / "user"),
        "XDG_CONFIG_HOME": str(work / "xdg"),
        "PATH": "/usr/bin:/bin",
        "THORN_HOME": str(work / home),
        "THORN_CACHE": "0",
        "THORN_CORES": "1",
        "THORN_REGISTRY": str(work / "registry"),
        "NO_COLOR": "1",
    }


def configure(label, server, *proxy_args, flags=(), private=True, network=False):
    stats = work / f"{label}.stats.json"
    peer = {
        "name": "loopback",
        "platform": platform,
        "process": {
            "program": sys.executable,
            "args": [str(proxy), "--stats", str(stats), *proxy_args, "--", str(thorn), "serve", *flags],
            "env": [f"{key}={value}" for key, value in environment(server).items()],
        },
    }
    if private:
        peer["allow_private"] = True
    if network:
        peer["allow_network"] = True
    config = work / f"{label}.json"
    config.write_text(json.dumps({"version": 1, "default": ["loopback"], "peers": [peer]}))
    return config, stats


def invoke(home, *args, config=None, fail=False):
    env = environment(home)
    if config is not None:
        env["THORN_PEERS_CONFIG"] = str(config)
    # A build can cold-start a peer and initialize its store under CI load.
    result = subprocess.run([thorn, *args], cwd=project, env=env, capture_output=True, text=True, timeout=90)
    assert (result.returncode != 0) == fail, (args, result.returncode, result.stdout, result.stderr)
    return result.stdout


def build(home, recipe, *flags, config=None):
    return json.loads(invoke(home, "build", *flags, "--json", recipe, config=config))


def record(result):
    (output,) = result["roots"]
    return Path(output["path"]).parents[1]


def check_counts(result, built, reused):
    assert (result["built"], result["reused"]) == (built, reused), result


def check_upload(stats, *, source_uploads, record_uploads, builds):
    metrics = json.loads(stats.read_text())
    frames = [frame for frame in metrics["frames"] if frame["direction"] == "request"]
    for kind, count in (("put_source", source_uploads), ("put_record", record_uploads)):
        blobs = [frame["blob_bytes"] for frame in frames if frame["type"] == kind]
        assert len(blobs) == count and all(blobs), metrics
        assert metrics["uploaded_blob_bytes"][kind] == sum(blobs), metrics
    assert metrics["build_requests"] == builds, metrics
    return metrics


def request_types(metrics):
    return [frame["type"] for frame in metrics["frames"] if frame["direction"] == "request"]


def check_empty(home, *, scratch=False):
    directories = ("store", "tmp") if scratch else ("store",)
    for name in directories:
        directory = work / home / name
        assert not directory.exists() or not list(directory.iterdir()), directory


def serve_build_request(server, candidate, allow_network, *flags):
    # Send a valid uncached build directly to test the server policy even when
    # the coordinator knows it should decline dispatch.
    header = struct.Struct(">4sIQ")

    def frame(rid, kind, body):
        encoded = json.dumps({"rid": rid, "type": kind, "body": body}).encode()
        return header.pack(b"THP1", len(encoded), 0) + encoded

    identity = json.loads((candidate / "identity.json").read_text())
    assert not identity["inputs"] and not identity["source"], identity
    request = frame(1, "hello", {"protocol": 1, "version": "test"}) + frame(2, "build", {
        "id": candidate.name,
        "identity": identity,
        "version": "",
        "input_digests": [],
        "allow_network": allow_network,
    })
    result = subprocess.run([thorn, "serve", *flags], cwd=project, env=environment(server), input=request,
                            capture_output=True, timeout=30)
    assert result.returncode == 0, result
    output = io.BytesIO(result.stdout)
    responses = []
    while prefix := output.read(header.size):
        assert len(prefix) == header.size, result.stdout
        magic, size, blob = header.unpack(prefix)
        assert magic == b"THP1" and blob == 0, result.stdout
        responses.append(json.loads(output.read(size)))
    assert responses[0]["type"] == "hello_ok" and responses[0]["rid"] == 1, responses
    error = responses[-1]
    assert error["type"] == "error" and error["rid"] == 2 and error["body"]["code"] == "denied", responses
    return error["body"]["problem"]["message"]


config, stats = configure("inspect", "builder", flags=("--max-jobs", "2"))
cache_config, cache_stats = configure("inspect-cache", "builder", flags=("--cache-only",))
inspect_config = json.loads(config.read_text())
(cache_peer,) = json.loads(cache_config.read_text())["peers"]
inspect_config["peers"].append({**cache_peer, "name": "cache-peer"})
config.write_text(json.dumps(inspect_config))
listing = invoke("inspection", "peers", "list", config=config)
assert "loopback" in listing and "cache-peer" in listing and platform in listing, listing
bad_config = work / "invalid-config.json"
for overrides in (
    {"default": ["missing"]},
    {"default": ["loopback", "loopback"]},
    {"peers": [cache_peer, cache_peer]},
    {"peers": [cache_peer, {"name": "unused", "platform": platform, "ssh": {"destination": "-bad"}}]},
):
    bad_config.write_text(json.dumps({**inspect_config, **overrides}))
    for args in (("peers", "list"), ("build", "--peer", "loopback", "hello.js")):
        issue = json.loads(invoke("invalid", *args, "--json", config=bad_config, fail=True))
        assert issue["kind"] == "Usage" and bad_config.name in issue["message"], issue
for args in (("--no-peers", "--peer", "loopback"), ("--no-peers", "--prefer-peer"),
             ("--peer", "loopback", "--peer", "loopback"), ("--peer", "unknown")):
    issue = json.loads(invoke("invalid", "build", *args, "--json", "hello.js", config=config, fail=True))
    assert issue["kind"] == "Usage", issue
assert not stats.exists() and not cache_stats.exists()
default_config = work / "xdg" / "thorn" / "peers.json"
default_config.parent.mkdir(parents=True)
default_config.write_text(config.read_text())
assert invoke("inspection", "peers") == listing
default_config.unlink()
probe_output = invoke("inspection", "peers", "probe", "loopback", config=config)
assert "loopback" in probe_output and platform in probe_output, probe_output
statuses = json.loads(invoke("inspection", "peers", "status", "--json", config=config))
status, cache_status = statuses
assert status["name"] == "loopback" and status["builder"]["platform"] == platform and status["protocol"] == 1, statuses
assert status["max_jobs"] == 2 and not status["cache_only"], statuses
assert cache_status["name"] == "cache-peer" and cache_status["cache_only"], statuses
assert request_types(check_upload(stats, source_uploads=0, record_uploads=0, builds=0)) == ["hello", "hello"]
assert request_types(check_upload(cache_stats, source_uploads=0, record_uploads=0, builds=0)) == ["hello"]
for args in (("--help",), ("--json",), ("--peer", "loopback"), ("--max-jobs",), ("--max-jobs", "0"),
             ("--fresh",), ("--logs",), ("--local-jobs", "0"), ("--local-jobs", "2", "--local-jobs", "1"),
             ("--max-jobs", "17"), ("--max-jobs", "0", "--max-jobs", "1"), ("--", "--cache-only")):
    response = subprocess.run([thorn, "serve", *args], cwd=project, env=environment("serve-options"),
                              input=b"", capture_output=True, timeout=10)
    assert response.returncode == (0 if args == ("--help",) else 2), response
    assert not response.stdout and response.stderr, response
malformed = subprocess.run([thorn, "serve"], cwd=project, env=environment("bad-frame"),
                           input=struct.pack(">4sIQ", b"BAD!", 2, 0) + b"{}", capture_output=True, timeout=10)
assert malformed.returncode != 0 and not malformed.stdout and b"THP1" in malformed.stderr, malformed

native = build("native", "hello.js")
check_counts(native, 1, 0)
native_record = record(native)
config, stats = configure("private-denied", "private-builder", private=False)
local = build("private-client", "hello.js", "--prefer-peer", config=config)
check_counts(local, 1, 0)
assert record(local).name == native_record.name and not stats.exists()
check_empty("private-builder")

config, stats = configure("remote", "builder", "--chunk-size", "7", flags=("--max-jobs", "2"))
remote = build("remote-client", "hello.js", "--prefer-peer", "--peer", "loopback", config=config)
check_counts(remote, 1, 0)
remote_record = record(remote)
assert remote_record.name == native_record.name
assert (remote_record / "digest").read_bytes() == (native_record / "digest").read_bytes()
assert (work / "builder" / "store" / remote_record.name / "digest").is_file()
measure = check_upload(stats, source_uploads=1, record_uploads=0, builds=1)
assert measure["downloaded_blob_bytes"]["get_record"] > 0, measure
assert any(frame["type"] == "log" for frame in measure["frames"]), measure
run_output = invoke("remote-client", "run", "--peer", "loopback", "hello.js", "--", "peer-probe", config=config)
assert run_output == "loopback-ok\n", run_output
direct_output = invoke("remote-client", "run", "--peer", "loopback", "hello", "--json", config=config)
assert direct_output == "hello\n", direct_output
child_flags = ["--peer", "child", "--no-peers", "--prefer-peer", "--max-jobs", "2", "--cache-only", "--allow-network", "--json"]
forwarded = invoke("remote-client", "run", "--no-peers", "hello", "--", "echo", *child_flags, config=bad_config)
assert forwarded == " ".join(child_flags) + "\n", forwarded
print("peer commands, private-source policy, matching IDs, and fragmented build passed")

config, stats = configure("warm", "builder")
warm = build("warm-client", "hello.js", config=config)
check_counts(warm, 0, 1)
assert record(warm).name == native_record.name
measure = check_upload(stats, source_uploads=0, record_uploads=0, builds=0)
assert measure["downloaded_blob_bytes"]["get_record"] > 0, measure

config, stats = configure("missing-input", "empty-builder")
first_layout = build("native", "compose.js", "--prefer-peer", config=config)
check_counts(first_layout, 1, 1)
measure = check_upload(stats, source_uploads=0, record_uploads=1, builds=1)
dependency_bytes = measure["uploaded_blob_bytes"]["put_record"]

config, stats = configure("resident-input", "builder")
resident = build("delta-client", "compose.js", "--prefer-peer", config=config)
check_counts(resident, 1, 1)
assert record(resident).name == record(first_layout).name
check_upload(stats, source_uploads=0, record_uploads=0, builds=1)

message.write_text("changed\n")
config, stats = configure("changed-input", "builder")
changed = build("delta-client", "compose.js", "--prefer-peer", config=config)
check_counts(changed, 2, 0)
assert record(changed).name != record(resident).name
assert (Path(changed["roots"][0]["path"]) / "copied").read_text() == "changed\n"
changed_bytes = check_upload(stats, source_uploads=1, record_uploads=0, builds=2)["uploaded_blob_bytes"]["put_source"]
message.write_text("original\n")
print(f"warm cache reused with zero builds. Uploads were {dependency_bytes} bytes for a missing dependency, "
      f"0 bytes with resident inputs, and {changed_bytes} bytes for one changed source snapshot")

config, stats = configure("cache-only", "builder", flags=("--cache-only",))
cached = build("cache-client", "hello.js", "--prefer-peer", config=config)
check_counts(cached, 0, 1)
assert record(cached).name == native_record.name
check_upload(stats, source_uploads=0, record_uploads=0, builds=0)
network_native = record(build("native", "network.js"))
assert "cache-only" in serve_build_request("builder", network_native, True, "--cache-only")
assert not (work / "builder" / "store" / network_native.name).exists()

config, stats = configure("server-denied", "network-off", network=True)
check_counts(build("server-denied-client", "network.js", "--prefer-peer", config=config), 1, 0)
check_upload(stats, source_uploads=0, record_uploads=0, builds=0)
check_empty("network-off")
assert "network access denied" in serve_build_request("network-off", network_native, True)

config, stats = configure("client-denied", "network-on", flags=("--allow-network",))
check_counts(build("client-denied-client", "network.js", "--prefer-peer", config=config), 1, 0)
check_upload(stats, source_uploads=0, record_uploads=0, builds=0)
check_empty("network-on")
assert "network access denied" in serve_build_request("network-on", network_native, False, "--allow-network")

config, stats = configure("network-allowed", "network-on", flags=("--allow-network",), network=True)
allowed = record(build("network-client", "network.js", "--prefer-peer", config=config))
assert allowed.name == network_native.name and (work / "network-on" / "store" / allowed.name / "digest").is_file()
check_upload(stats, source_uploads=0, record_uploads=0, builds=1)
print("cache-only serving and two-sided network policy passed")

for mode in ("identity", "digest", "blob", "references"):
    config, stats = configure(f"tamper-{mode}", "builder", "--tamper", mode)
    home = f"tamper-client-{mode}"
    problem = json.loads(invoke(home, "build", "--peer", "loopback", "--json", "hello.js", config=config, fail=True))
    assert problem["kind"] == "Integrity" and "peer" in problem["message"], problem
    check_empty(home, scratch=True)
    assert "get_record" in request_types(check_upload(stats, source_uploads=0, record_uploads=0, builds=0))
print("tampered identities, digests, blobs, and references rejected without publication")

config, stats = configure("lost-ack", "ack-builder", "--drop-after-build-ok", flags=("--allow-network",), network=True)
recovered = build("ack-client", "network.js", "--prefer-peer", config=config)
check_counts(recovered, 0, 1)
assert record(recovered).name == network_native.name
trace = request_types(check_upload(stats, source_uploads=0, record_uploads=0, builds=1))
assert trace[-4:] == ["build", "hello", "have", "get_record"], trace

config, stats = configure("partial", "partial-builder", "--drop-mid-transfer")
response = invoke("partial-client", "build", "--prefer-peer", "--json", "hello.js", config=config, fail=True)
problem = json.loads(response)
assert problem["kind"] == "Io", problem
check_empty("partial-client", scratch=True)
part = check_upload(stats, source_uploads=1, record_uploads=0, builds=1)
assert (work / "partial-builder" / "store" / native_record.name / "digest").is_file()
config, stats = configure("partial-retry", "partial-builder")
retry = build("partial-client", "hello.js", "--prefer-peer", config=config)
check_counts(retry, 0, 1)
assert record(retry).name == native_record.name
whole = check_upload(stats, source_uploads=0, record_uploads=0, builds=0)
trace = request_types(whole)
assert "have" in trace and trace[-1] == "get_record", trace
assert 0 < part["downloaded_blob_bytes"]["get_record"] < whole["downloaded_blob_bytes"]["get_record"]
print("lost acknowledgement and partial download recovered with one build each")

invalid = work / "invalid.json"
invalid.write_text("{")
missing = work / "missing.json"
for explicit in (invalid, missing):
    failure = json.loads(invoke("config-error", "build", "--json", "hello.js", config=explicit, fail=True))
    assert explicit.name in failure["message"] or "THORN_PEERS_CONFIG" in failure["message"], failure
config, stats = configure("disabled", "builder")
for explicit in (config, invalid, missing):
    bypassed = build("no-peers-client", "hello.js", "--no-peers", config=explicit)
    assert record(bypassed).name == native_record.name
assert not stats.exists()
print("explicit configuration errors and --no-peers bypass passed")
PY
