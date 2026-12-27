#!/usr/bin/env bash
# Exercise check execution, verified receipts, and source filters in real sandboxes.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
case "$(uname -sm)" in
  'Darwin arm64') platform=darwin-arm64 ;;
  'Linux x86_64') platform=linux-amd64 ;;
  *) echo 'check suite requires Darwin arm64 or Linux x86_64'; exit 77 ;;
esac
mkdir -p .cache
work=$(mktemp -d "$PWD/.cache/checks.XXXXXXXX")
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT

python3 -I -u - "$work" "${THORN_BIN:-$PWD/thorn}" "$PWD/tests/peer-proxy.py" "$platform" <<'PY'
from collections import Counter
from glob import escape, iglob
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

work, thorn, proxy = (Path(arg).resolve() for arg in sys.argv[1:4])
platform = sys.argv[4]
main, linked = work / "main", work / "wt2"
user = work / "user"
registry = work / "registry"
user.mkdir()
(registry / ".index").mkdir(parents=True)


def home(label):
    return work / label / "home"


def environment(label, peers=False):
    return {
        "PATH": "/usr/bin:/bin", "HOME": str(user), "XDG_CONFIG_HOME": str(user / "config"),
        "THORN_HOME": str(home(label)), "THORN_REGISTRY": str(registry), "THORN_CACHE": "0",
        "THORN_OFFLINE": "0" if peers else "1", "THORN_CORES": "1", "THORN_LOCAL_JOBS": "2", "NO_COLOR": "1",
    }


class Harness:
    def __init__(self):
        self.calls = {}
        self.homes = set()
        self.attempts = Counter()
        self.seen = set()
        self.waiting = []

    def start(self, label, *args, cwd=main, config=None):
        self.homes.add(label)
        env = environment(label, peers=config is not None)
        if config is not None:
            env["THORN_PEERS_CONFIG"] = str(config)
        tag = work / f"call-{len(self.calls)}"
        out, err = tag.with_suffix(".out"), tag.with_suffix(".err")
        with out.open("w") as stdout, err.open("w") as stderr:
            call = subprocess.Popen([thorn, *args], cwd=cwd, env=env, stdout=stdout, stderr=stderr,
                                    stdin=subprocess.DEVNULL, start_new_session=True)
        self.calls[call] = out, err
        return call

    def stdout(self, call):
        return self.calls[call][0].read_text()

    def stderr(self, call):
        return self.calls[call][1].read_text()

    def details(self, calls):
        return [(call.args, call.poll(), self.stdout(call), self.stderr(call)[-9000:]) for call in calls]

    def scan(self):
        # Scripts cannot finish before the harness observes their start. The
        # marker is in the sandbox's disposable output, outside the store.
        # iglob tolerates intermediate directories vanishing during cleanup.
        for label in self.homes:
            root = escape(str(home(label) / "tmp"))
            for marker in map(Path, iglob(f"{root}/run-*/*/result.casket-*/outputs/output_out/started")):
                if marker in self.seen:
                    continue
                try:
                    action = marker.read_text().strip()
                except FileNotFoundError:
                    continue
                self.seen.add(marker)
                self.attempts[label, action] += 1
                self.waiting.append(marker.parent)

    def wait(self, label, calls, ready):
        deadline = time.monotonic() + 90
        while True:
            finished = all(call.poll() is not None for call in calls)
            self.scan()
            if ready():
                return
            if finished or time.monotonic() >= deadline:
                raise AssertionError((label, self.attempts, self.details(calls)))
            time.sleep(0.02)

    def finish(self, calls, before, expected, *, codes=(0,), payload="", release=True):
        def done():
            extra = self.attempts - before - expected
            assert not extra, (extra, self.details(calls))
            if release:
                for output in self.waiting:
                    staged = output / "proceed.tmp"
                    staged.write_text(payload)
                    staged.replace(output / "proceed")
            self.waiting.clear()
            return all(call.poll() is not None for call in calls)

        self.wait("CLI completion", calls, done)
        assert self.attempts - before == expected, (self.attempts - before, expected, self.details(calls))
        assert all(call.returncode in codes for call in calls), self.details(calls)
        return [self.stdout(call) for call in calls]

    def run(self, label, *args, steps=(), executor=None, codes=(0,), payload="", **kwargs):
        before = self.attempts.copy()
        call = self.start(label, *args, **kwargs)
        expected = Counter((executor or label, step) for step in steps)
        return self.finish([call], before, expected, codes=codes, payload=payload)[0]

    def close(self):
        for call in self.calls:
            if call.poll() is None:
                try:
                    os.killpg(call.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                call.wait(timeout=5)


def action(kind, name, script, expressions=(), **fields):
    gate = rf'''printf '%s\n' '{name}' > "$out/started.tmp"
        mv "$out/started.tmp" "$out/started"
        while [ ! -f "$out/proceed" ]; do sleep 0.05; done
        fixture_payload=$(cat "$out/proceed")
        rm "$out/started" "$out/proceed"
    '''
    properties = [f"{key}: {json.dumps(value)}" for key, value in dict(name=name, script=gate + script, **fields).items()]
    return f"thorn.{kind}({{{', '.join([*properties, *expressions])}}})"


def git(*args, cwd=main):
    env = {"PATH": os.environ["PATH"], "HOME": str(user), "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.check_output(["git", "-C", cwd, *args], env=env, timeout=20, text=True).strip()


def prepare_worktrees():
    main.mkdir()
    (main / ".gitignore").write_text("/.cache-local/\n*.tmp\n")
    (main / "message").write_text("original\n")
    (main / "nested" / ".cache-local").mkdir(parents=True)
    (main / "nested" / ".cache-local" / "keep").write_text("root-relative literal\n")
    (main / "lint-fixture.tmp").mkdir()
    (main / "lint-fixture.tmp" / "rules").write_text("strict\n")
    (main / "peer-source").mkdir()
    (main / "peer-source" / "note").write_text("peer transcript\n")
    # A single selector and selectors after -- must win over this directory.
    (main / "unit").mkdir()
    (main / "unit" / "project.js").write_text('export default thorn.check({name:"nested", script:"true"})\n')

    app = action("build", "app", r'''
        test ! -e .git
        test ! -e .cache-local
        test ! -e scratch.tmp
        test -f nested/.cache-local/keep
        test ! -e nested/debris.tmp
        test ! -e lint-fixture.tmp
        mkdir "$out/bin"
        read -r message < message
        printf '%s\n' '#!/bin/sh' "printf '%s\\n' '$message'" > "$out/bin/app"
        chmod +x "$out/bin/app"
    ''', source={"path": ".", "exclude": [".cache-local", "*.tmp"]})
    depends_on_app = ("inputs: [app]", 'env: {APP: app.path("bin/app")}')
    unit = action("check", "unit", 'result=$("$APP"); printf "unit: %s\\n" "$result"', expressions=depends_on_app)
    lint = action("check", "lint", 'result=$("$APP"); printf "lint: %s, %s\\n" "$result" "$(cat rules)"',
                  expressions=depends_on_app, source="./lint-fixture.tmp")
    (main / "project.js").write_text(f"const app = {app}\nconst unit = {unit}\nconst lint = {lint}\nexport default [app, unit, lint]\n")
    flight = action("check", "slow", 'printf "single execution\\n"')
    (main / "slow.js").write_text(f"export default {flight}\n")
    failing = action("check", "failing", r'''
        printf 'omitted diagnostic\n%9000s\n' x | tr ' ' x
        printf 'check diagnostic tail\n' >&2
        printf 'forged receipt\n' > "$out/check.json"
        exit 17
    ''')
    (main / "failing.js").write_text(f"export default {failing}\n")
    (registry / "failing").mkdir()
    (registry / "failing" / "default.js").write_text(f"export default {failing}\n")
    (registry / ".index" / "failing.json").write_text('{"versions":["1.0.0"],"fixed":true}')
    for name in ("alpha", "beta"):
        (registry / name).mkdir()
        package = action("build", name, "true")
        check = action("check", "unit", "exit 1")
        (registry / name / "default.js").write_text(f"export default {{package: {package}, checks: [{check}]}}\n")
        (registry / ".index" / f"{name}.json").write_text('{"versions":["1.0.0"],"fixed":true}')
    cancellable = action("check", "cancellable", 'printf "finished after release\\n"')
    (main / "cancel.js").write_text(f"export default {cancellable}\n")
    transcript = action("check", "transcript", 'printf "%s\\n" "$fixture_payload"')
    (main / "transcript.js").write_text(f"export default {transcript}\n")

    artifact = action("build", "artifact", 'printf "%s\\n" "$fixture_payload" > "$out/value"')
    observes = action("check", "observes", 'cat "$VALUE"', expressions=("inputs: [artifact]", 'env: {VALUE: artifact.path("value")}'))
    (main / "artifact.js").write_text(f"const artifact = {artifact}\nconst observes = {observes}\nexport default [artifact, observes]\n")
    remote = action("check", "peer-check", 'test ! -e ignored.tmp; cat note; echo peer-stderr >&2',
                    source={"path": "./peer-source", "exclude": ["*.tmp"]})
    (main / "peer.js").write_text(f"export default {remote}\n")
    pair = [action("check", name, 'echo private-output') for name in ("left", "right")]
    (main / "pair.js").write_text(f"export default [{', '.join(pair)}]\n")

    git("init", "-q", "-b", "main")
    git("add", ".")
    git("add", "-f", "lint-fixture.tmp/rules")
    git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture")
    git("worktree", "add", "-q", "--detach", str(linked), "HEAD")
    (main / "peer-source" / "ignored.tmp").write_text("must not reach the peer\n")
    assert (main / ".git").is_dir() and (linked / ".git").is_file()


def tested(raw, *expected, logs=None):
    report = json.loads(raw)
    reused = sum(cached for _, cached in expected)
    assert (report["passed"], report["executed"], report["reused"]) == (len(expected), len(expected) - reused, reused), report
    checks = report["checks"]
    assert [(check["name"], check["reused"], check["status"]) for check in checks] == [
        (name, cached, "passed") for name, cached in expected
    ], report
    if logs is None:
        assert all("output" not in check for check in checks), report
    else:
        assert [check["output"] for check in checks] == logs, report
    return checks


def built(raw, name, executed, reused):
    report = json.loads(raw)
    assert (report["built"], report["reused"]) == (executed, reused), report
    root, = report["roots"]
    assert root["name"] == name, report
    return Path(root["path"]).parents[1]


def identities(checks):
    return [(check["id"], check["digest"]) for check in checks]


def receipt(label, check, output):
    record = home(label) / "store" / check["id"]
    files = record / "files" / "out"
    assert sorted(path.name for path in files.iterdir()) == ["check.json", "output.txt"], files
    assert (files / "output.txt").read_text() == output
    verdict = {"version": 1, "name": check["name"], "status": "passed", "exit_code": 0, "harness": "thorn-check-v1"}
    assert (files / "check.json").read_text() == json.dumps(verdict, separators=(",", ":"))
    key = hashlib.sha256((record / "identity.json").read_bytes()).hexdigest()
    assert record.name == f'{key}-{check["name"]}'
    assert (record / "digest").read_text().strip() == check["digest"]
    return record


def worktree_cache(h):
    label = "worktree-cache"
    app = built(h.run(label, "build", "--json", steps=["app"]), "app", 1, 0)
    assert list((home(label) / "store").iterdir()) == [app]
    cold = tested(h.run(label, "test", "--json", "--logs", steps=["unit", "lint"]),
                  ("unit", False), ("lint", False), logs=["unit: original\n", "lint: original, strict\n"])
    for check in cold:
        receipt(label, check, check["output"])

    (linked / ".cache-local").mkdir()
    (linked / ".cache-local" / "big.bin").write_bytes(b"x" * (1024 * 1024))
    (linked / "scratch.tmp").write_text("untracked root junk\n")
    (linked / "nested" / "debris.tmp").write_text("untracked nested junk\n")
    git("check-ignore", "-q", ".cache-local/big.bin", cwd=linked)
    git("check-ignore", "-q", "scratch.tmp", cwd=linked)
    warm = tested(h.run(label, "test", "--logs", "--json", cwd=linked),
                  ("unit", True), ("lint", True), logs=[check["output"] for check in cold])
    assert identities(warm) == identities(cold)
    human = h.run(label, "test", "--logs", cwd=linked)
    assert "unit" in human and "lint" in human and human.count("passed (cached)") == 2, human
    assert all(check["output"].strip() in human for check in cold), human
    assert all(count in human for count in ("2 passed", "0 executed", "2 reused")), human

    (linked / "message").write_text("edited\n")
    edited = tested(h.run(label, "test", "--json", "--logs", cwd=linked, steps=["app", "unit", "lint"]),
                    ("unit", False), ("lint", False), logs=["unit: edited\n", "lint: edited, strict\n"])
    edited_app = built(h.run(label, "build", "--json", cwd=linked), "app", 0, 1)
    assert edited_app != app and all(a["id"] != b["id"] for a, b in zip(cold, edited))

    (linked / "lint-fixture.tmp" / "rules").write_text("relaxed\n")
    isolated = tested(h.run(label, "test", "--json", "--logs", cwd=linked, steps=["lint"]),
                      ("unit", True), ("lint", False), logs=["unit: edited\n", "lint: edited, relaxed\n"])
    assert identities(isolated[:1]) == identities(edited[:1]) and isolated[1]["id"] != edited[1]["id"]
    assert built(h.run(label, "build", "--json", cwd=linked), "app", 0, 1) == edited_app
    print("linked worktrees: filtered junk reused both checks, source edits rebuilt the app and checks, lint-only edit reran lint")


def single_flight(h):
    label = "single-flight"
    before = h.attempts.copy()
    calls = [h.start(label, "test", "--json", "./slow.js", cwd=tree) for tree in (main, linked, main, linked)]
    expected = Counter({(label, "slow"): 1})
    h.wait("three followers waiting for the cold check", calls, lambda: h.attempts - before == expected and
           sum("another build of this step" in h.stderr(call) for call in calls) == 3)
    reports = h.finish(calls, before, expected)
    reuse_flags = [json.loads(raw)["reused"] for raw in reports]
    assert sorted(reuse_flags) == [0, 1, 1, 1], reports
    checked = [tested(raw, ("slow", bool(reused))) for raw, reused in zip(reports, reuse_flags)]
    assert all(identities(result) == identities(checked[0]) for result in checked)
    receipt(label, checked[0][0], "single execution\n")
    print("single-flight: 4 concurrent callers, 1 sandbox execution, 3 verified reuses")


def selection_and_fresh(h):
    label = "selection"
    cold, = tested(h.run(label, "test", "unit", "--json", steps=["app", "unit"]), ("unit", False))
    app, = (home(label) / "store").glob("*-app")
    cached = receipt(label, cold, "unit: original\n")
    old_inodes = app.stat().st_ino, cached.stat().st_ino
    assert not list((home(label) / "store").glob("*-lint"))
    issue = json.loads(h.run(label, "test", "missing", "--json", codes=(1,)))
    assert issue["kind"] == "NotFound" and "missing" in issue["message"] and "unit, lint" in issue["message"], issue
    issue = json.loads(h.run(label, "test", "./missing.js", "unit", "--json", codes=(1,)))
    assert issue["kind"] == "NotFound" and "missing.js" in issue["message"] and "unknown check" not in issue["message"], issue
    tested(h.run(label, "test", "./project.js", "unit", "unit", "--json"), ("unit", True))
    tested(h.run(label, "test", "--json", "--", "unit", "unit"), ("unit", True))
    tested(h.run(label, "test", "./main", "unit", "--json", cwd=work), ("unit", True))
    tested(h.run(label, "test", "main", "unit", "--json", cwd=work), ("unit", True))
    for flags in (("--no-peers", "--peer", "missing"), ("--prefer-peer", "--no-peers")):
        issue = json.loads(h.run(label, "test", *flags, "--json", codes=(2,)))
        assert issue["kind"] == "Usage" and "conflicts" in issue["message"], issue
    (work / "linked-directory").symlink_to(main, target_is_directory=True)
    tested(h.run(label, "test", "./linked-directory", "unit", "--local-jobs", "2", "--cores", "1", "--platform", platform,
                 "--no-peers", "--json", cwd=work), ("unit", True))
    fresh = tested(h.run(label, "test", "--fresh", "unit", "--json", "--logs", steps=["unit"]),
                   ("unit", False), logs=["unit: original\n"])
    assert identities(fresh) == identities([cold]) and receipt(label, fresh[0], "unit: original\n") == cached
    assert (app.stat().st_ino, cached.stat().st_ino) == old_inodes
    human = h.run(label, "test", "--fresh", "unit", steps=["unit"])
    assert "unit" in human and "passed (executed)" in human and "unit: original" not in human, human

    args = ("test", "--json", "--logs", "./transcript.js")
    old, = tested(h.run(label, *args, steps=["transcript"], payload="stable"), ("transcript", False), logs=["stable\n"])
    issue = json.loads(h.run(label, *args, "--fresh", steps=["transcript"], payload="changed", codes=(1,)))
    assert issue["kind"] == "Integrity" and "differs from the cached receipt" in issue["message"], issue
    warm = tested(h.run(label, *args), ("transcript", True), logs=["stable\n"])
    assert identities(warm) == identities([old])
    # Both publications export a check named unit. Building them together
    # selects the two packages without merging their check namespaces.
    packages = json.loads(h.run(label, "build", "alpha", "beta", "--json", steps=["alpha", "beta"]))
    assert [item["name"] for item in packages["roots"]] == ["alpha", "beta"], packages
    print("selection and fresh: explicit targets, selector errors, cached dependency, stable receipt and changed transcript rejection")


def failure_and_cancel(h):
    label = "failure"
    for _ in range(2):
        raw = h.run(label, "test", "--json", "./failing.js", steps=["failing"], codes=(3,))
        issue = json.loads(raw)
        assert (issue["kind"], issue["exit_code"], issue["step"]) == ("BuildFailed", 17, "failing"), issue
        tail = issue["diagnostic"]
        assert tail.endswith("check diagnostic tail") and 0 < len(tail.encode()) <= 8192 and "omitted diagnostic" not in tail
        assert not list((home(label) / "store").iterdir())

    run = h.start(label, "run", "./failing.js", "--", "failing")
    install = h.start(label, "install", "failing", "--json")
    h.finish([run, install], h.attempts.copy(), Counter(), codes=(2,))
    assert "only checks" in h.stderr(run) and "check receipt" in h.stderr(install), h.details([run, install])
    assert not list((home(label) / "store").iterdir())

    label = "cancel"
    before = h.attempts.copy()
    attempt = Counter({(label, "cancellable"): 1})
    cancel = h.start(label, "test", "--json", "./cancel.js")
    h.wait("cancellable check reached its sandbox", [cancel], lambda: h.attempts - before == attempt)
    cancel.send_signal(signal.SIGINT)
    raw, = h.finish([cancel], before, attempt, codes=(130,), release=False)
    assert json.loads(raw)["kind"] == "Cancelled", raw
    assert not list((home(label) / "tmp").iterdir())
    assert not list((home(label) / "store").iterdir())
    tested(h.run(label, "test", "--json", "--logs", "./cancel.js", steps=["cancellable"]),
           ("cancellable", False), logs=["finished after release\n"])
    print("failure and cancellation: diagnostic tail, nonzero exits, zero publication, successful retries, activation rejected")


def artifact_change(h):
    label = "artifact-bytes"
    old, = tested(h.run(label, "test", "--json", "--logs", "./artifact.js", steps=["artifact", "observes"], payload="one"),
                  ("observes", False), logs=["one\n"])
    old_check = receipt(label, old, "one\n")
    app, = (home(label) / "store").glob("*-artifact")
    backup = work / "original-artifact"
    app.rename(backup)
    same_id = built(h.run(label, "build", "--json", "./artifact.js", steps=["artifact"], payload="two"), "artifact", 1, 0)
    assert same_id == app and (app / "identity.json").read_bytes() == (backup / "identity.json").read_bytes()
    assert (app / "digest").read_bytes() != (backup / "digest").read_bytes()
    assert (app / "files/out/value").read_text() == "two\n" and old_check.is_dir()
    new, = tested(h.run(label, "test", "--json", "--logs", "./artifact.js", steps=["observes"]), ("observes", False), logs=["two\n"])
    assert new["id"] != old["id"] and new["digest"] != old["digest"]
    receipt(label, old, "one\n")
    for check, dependency in ((old, backup), (new, app)):
        record = home(label) / "store" / check["id"]
        identity = json.loads((record / "identity.json").read_text())
        (edge,) = identity["inputs"]
        assert edge == {"id": app.name, "slot": "out"}, edge
        expected = [{**edge, "digest": (dependency / "digest").read_text().strip()}]
        commitment = hashlib.sha256(json.dumps(expected, separators=(",", ":")).encode()).hexdigest()
        binding = next(var for var in identity["action"]["env"] if var["name"] == "THORN_CHECK_INPUTS")
        assert binding["value"]["text"] == commitment, binding
    warm = tested(h.run(label, "test", "--json", "--logs", "./artifact.js"), ("observes", True), logs=["two\n"])
    assert identities(warm) == identities([new])
    print("same action ID with changed canonical dependency bytes: old receipt remained present, new check executed and reused")


def peer_checks(h):
    def configure(label, server, private, *flags, jobs=1):
        h.homes.add(server)
        stats = work / f"{label}.stats.json"
        peer = {
            "name": "loopback", "platform": platform, "allow_private": private, "max_jobs": jobs,
            "process": {
                "program": sys.executable,
                "args": [str(proxy), "--stats", str(stats), "--", str(thorn), "serve", *flags],
                "env": [f"{key}={value}" for key, value in environment(server).items()],
            },
        }
        config = work / f"{label}.json"
        config.write_text(json.dumps({"version": 1, "default": ["loopback"], "peers": [peer]}))
        return config, stats

    args = ("test", "--peer", "loopback", "--prefer-peer", "--logs", "--json", "./peer.js", "peer-check")
    transcript = "peer transcript\npeer-stderr\n"
    denied, denied_stats = configure("denied", "denied-server", False)
    local = tested(h.run("denied", *args, config=denied, steps=["peer-check"]), ("peer-check", False), logs=[transcript])
    assert not denied_stats.exists() and not home("denied-server").exists()

    allowed, stats = configure("allowed", "server", True)
    remote = tested(h.run("client", *args, config=allowed, steps=["peer-check"], executor="server"),
                    ("peer-check", False), logs=[transcript])
    assert identities(local) == identities(remote)
    caller_record = receipt("client", remote[0], transcript)
    server_record = receipt("server", remote[0], transcript)
    assert (caller_record / "identity.json").read_bytes() == (server_record / "identity.json").read_bytes()
    measured = stats.read_bytes()
    metrics = json.loads(measured)
    assert metrics["build_requests"] == 1 and metrics["uploaded_blob_bytes"]["put_source"] > 0, metrics
    assert metrics["downloaded_blob_bytes"]["get_record"] > 0, metrics
    assert all(frame["type"] != "log" for frame in metrics["frames"]), metrics
    assert not list((home("server") / "peer-trees").glob("*/ignored.tmp"))

    (linked / "peer-source" / "ignored.tmp").write_text("filtered on peer\n")
    warm = tested(h.run("client", *args, cwd=linked, config=allowed), ("peer-check", True), logs=[transcript])
    assert identities(warm) == identities(remote) and stats.read_bytes() == measured

    cache_only, cache_stats = configure("cache-only", "server", True, "--cache-only")
    imported = tested(h.run("new-client", *args, cwd=linked, config=cache_only), ("peer-check", True), logs=[transcript])
    assert identities(imported) == identities(remote)
    receipt("new-client", imported[0], transcript)
    metrics = json.loads(cache_stats.read_bytes())
    assert metrics["build_requests"] == 0 and metrics["downloaded_blob_bytes"]["get_record"] > 0, metrics

    features = {"thorn-check-v1", "source-exclude-v1"}
    for command in (("probe", "loopback"), ("status",)):
        display = h.run("client", "peers", *command, config=allowed)
        assert all(feature in display for feature in features), display
        data = json.loads(h.run("client", "peers", *command, "--json", config=allowed))
        status = data if command[0] == "probe" else data[0]
        assert set(status["features"]) == features, data
    pair, trace = configure("pair", "pair-server", True, "--max-jobs", "2", jobs=2)
    before = h.attempts.copy()
    call = h.start("pair-client", "test", "./pair.js", "--prefer-peer", "--cores", "1", "--json", config=pair)
    expected = Counter({("pair-server", "left"): 1, ("pair-server", "right"): 1})
    raw, = h.finish([call], before, expected)
    tested(raw, ("left", False), ("right", False))
    assert "private-output" not in h.stderr(call), h.stderr(call)
    frames = [frame["type"] for frame in json.loads(trace.read_text())["frames"]]
    assert [kind for kind in frames if kind in ("build", "built", "log")] == ["build", "built"] * 2, frames
    print("THP1: private denial sent zero requests, opted-in peer executed once, both local and peer cache hits replayed the receipt")


harness = Harness()
try:
    prepare_worktrees()
    worktree_cache(harness)
    single_flight(harness)
    selection_and_fresh(harness)
    failure_and_cancel(harness)
    artifact_change(harness)
    peer_checks(harness)
finally:
    harness.close()
PY
