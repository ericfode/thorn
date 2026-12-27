#!/usr/bin/env bash
# Exercise concurrent CLI processes against one isolated store per scenario.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/lib.sh
case "$(uname -sm)" in
  'Darwin arm64') platform=darwin-arm64 ;;
  'Linux x86_64') platform=linux-amd64 ;;
  *) echo 'local concurrency suite requires Darwin arm64 or Linux x86_64'; exit 77 ;;
esac
mkdir -p .cache
work=$(mktemp -d "$PWD/.cache/concurrency.XXXXXXXX")
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT

python3 -I -u - "$work" "${THORN_BIN:-$PWD/thorn}" "$platform" <<'PY'
from collections import Counter
import fcntl
from glob import escape, iglob
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time

work, thorn = (Path(arg).resolve() for arg in sys.argv[1:3])
platform = sys.argv[3]
registry = work / "registry"
(registry / ".index").mkdir(parents=True)
main = work / "main"
main.mkdir()
trees = [work / f"linked-{i}" for i in range(4)]
scenarios = []


class Scenario:
    def __init__(self, name, **env):
        self.directory = work / name
        self.home = self.directory / "home"
        self.user = self.directory / "user"
        self.user.mkdir(parents=True)
        self.env = {
            "PATH": "/usr/bin:/bin", "HOME": str(self.user), "XDG_CONFIG_HOME": str(self.user / "config"),
            "THORN_HOME": str(self.home), "THORN_REGISTRY": str(registry), "THORN_CORES": "1",
            "THORN_LOCAL_JOBS": "2", "THORN_OFFLINE": "1", "THORN_CACHE": "0", "NO_COLOR": "1",
            **env,
        }
        self.processes = {}
        self.logs = {}
        scenarios.append(self)

    def start(self, *args, cwd=main, stdin=False, **env):
        tag = self.directory / f"call-{len(self.processes)}"
        out, err = tag.with_suffix(".out"), tag.with_suffix(".err")
        with out.open("w") as stdout, err.open("w") as stderr:
            process = subprocess.Popen([thorn, *args], cwd=cwd, env={**self.env, **env}, stdout=stdout, stderr=stderr,
                                       stdin=subprocess.PIPE if stdin else subprocess.DEVNULL, start_new_session=True)
        self.processes[process] = out, err
        return process

    def stdout(self, process):
        return self.processes[process][0].read_text()

    def stderr(self, process):
        return self.processes[process][1].read_text()

    def scratch(self, pattern):
        # A worker may remove any intermediate directory while we scan it.
        return map(Path, iglob(f"{escape(str(self.home / 'tmp'))}/{pattern}"))

    def scan(self):
        # Keep each log open across workspace cleanup to count sandbox
        # attempts independently of the records that make it to the store.
        for path in self.scratch("run-*/*/build.log"):
            if path not in self.logs:
                try:
                    self.logs[path] = path.open("rb")
                except FileNotFoundError:
                    pass

    def markers(self, phase):
        self.scan()
        markers = Counter()
        for log in self.logs.values():
            log.seek(0)
            for match in re.finditer(rb"^probe ([-a-z0-9]+) " + phase.encode() + rb"$", log.read(), re.M):
                markers[match[1].decode()] += 1
        return markers

    def gates(self, name):
        gates = []
        for marker in self.scratch("run-*/*/result.casket-*/outputs/output_out/started"):
            try:
                if marker.read_text().strip() == name:
                    gates.append(marker.with_name("proceed"))
            except FileNotFoundError:
                pass
        return gates

    def release(self, name, previous=()):
        gates = [path for path in self.gates(name) if path not in previous]
        assert len(gates) == 1, (name, gates)
        gate, = gates
        gate.touch()

    def wait(self, label, condition, timeout=90):
        deadline = time.monotonic() + timeout
        while True:
            self.scan()
            if condition():
                return
            if time.monotonic() >= deadline:
                details = [(p.args, p.poll(), self.stderr(p)) for p in self.processes]
                raise AssertionError((label, self.markers("start"), details))
            time.sleep(0.01)

    def finish(self, *processes, codes=(0,), timeout=90):
        self.wait("command completion", lambda: all(p.poll() is not None for p in processes), timeout)
        for p in processes:
            assert p.returncode in codes, (p.args, p.returncode, self.stdout(p), self.stderr(p))
        return [self.stdout(p) for p in processes]

    def run(self, *args, codes=(0,), **kwargs):
        process = self.start(*args, **kwargs)
        return self.finish(process, codes=codes)[0]

    def close(self):
        for p in self.processes:
            if p.poll() is None:
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                p.wait(timeout=5)
            if p.stdin is not None:
                p.stdin.close()
        for log in self.logs.values():
            log.close()


def action(name, script, **fields):
    return f"thorn.build({json.dumps(dict(name=name, script=script, **fields))})"


def slow(name, seconds, work_script="", *, held=False, **fields):
    # The sandbox writes the interval boundaries. Contents stay deterministic.
    # Hold a sandbox where the test needs another caller to reach a known state.
    gate = '''while [ ! -f "$out/proceed" ]; do sleep 0.05; done
              rm "$out/proceed"''' if held else ""
    return action(name, f'''
        echo {name} > "$out/started"
        echo "probe {name} start"
        {gate}
        sleep {seconds}
        {work_script}
        touch "$out/ended"
        echo "probe {name} end"
    ''', **fields)


def recipe(folder, name, *steps):
    (folder / f"{name}.js").write_text("export default [" + ",\n".join(steps) + "]\n")


def outputs(raw, built, reused):
    report = json.loads(raw)
    assert (report["built"], report["reused"]) == (built, reused), report
    return [Path(root["path"]) for root in report["roots"]]


def record(output):
    path = output.parents[1]
    body = (path / "identity.json").read_bytes()
    identity = json.loads(body)
    assert identity["policy"] == f"thorn:{platform.split('-')[0]}-v5", identity
    assert path.name == f'{hashlib.sha256(body).hexdigest()}-{identity["action"]["name"]}', path
    assert re.fullmatch(r"[0-9a-f]{64}", (path / "digest").read_text().strip()), path
    return path


def peak_overlap(paths, expected):
    intervals = [(path.joinpath("started").stat().st_mtime_ns, path.joinpath("ended").stat().st_mtime_ns)
                 for path in paths]
    assert all(start < end for start, end in intervals), intervals
    edges = [(when, change) for start, end in intervals for when, change in ((start, 1), (end, -1))]
    active = peak = 0
    for _, change in sorted(edges):
        active += change
        peak = max(peak, active)
    assert active == 0 and peak == expected, (peak, intervals)
    elapsed = (max(end for _, end in intervals) - min(start for start, _ in intervals)) / 1e9
    serial = sum(end - start for start, end in intervals) / 1e9
    return elapsed, serial


def try_lock(path):
    with path.open("rb") as fd:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            return False


def git(*args, cwd=main):
    env = {"PATH": os.environ["PATH"], "HOME": str(work), "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.check_output(["git", "-C", cwd, *args], env=env, timeout=20, text=True).strip()


def prepare_worktrees():
    (main / "message").write_text("one\n")
    recipe(main, "same", slow("same", 1, 'cat message > "$out/message"', held=True, source="."))
    for i in range(4):
        recipe(main, f"independent-{i}", slow(f"independent-{i}", 2, held=True))
    recipe(main, "pair", slow("pair-left", 2), slow("pair-right", 2))
    recipe(main, "warm", action("warm", 'echo cached > "$out/message"'))
    recipe(main, "crash", slow("crash", 1, held=True))
    recipe(main, "peer", slow("peer", 1, held=True))
    recipe(main, "source-sharing", *(action(f"source-{i}", 'cat message > "$out/message"', source=".")
                                     for i in range(3)))
    git("init", "-q", "-b", "main")
    git("add", ".")
    git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture")
    for tree in trees:
        git("worktree", "add", "-q", "--detach", str(tree), "HEAD")
    assert (main / ".git").is_dir() and all((tree / ".git").is_file() for tree in trees)


def single_flight():
    case = Scenario("single-flight")
    calls = [case.start("build", "--json", "same.js", cwd=tree) for tree in trees]
    case.wait("three followers waiting on the cold step", lambda: case.markers("start") == {"same": 1} and
              sum("another build of this step" in case.stderr(p) for p in calls) == 3)
    case.release("same")
    reports = [json.loads(raw) for raw in case.finish(*calls)]
    assert sorted((r["built"], r["reused"]) for r in reports) == [(0, 1)] * 3 + [(1, 0)], reports
    paths = [record(Path(r["roots"][0]["path"])) for r in reports]
    assert len(set(paths)) == 1 and case.markers("start") == {"same": 1} and case.markers("end") == {"same": 1}
    warm = case.run("build", "--json", "same.js")
    assert record(outputs(warm, 0, 1)[0]) == paths[0]
    for p, report in zip(calls, reports):
        if report["reused"]:
            assert "another build of this step" in case.stderr(p) and " · waited " in case.stderr(p), case.stderr(p)

    gitfile = trees[0] / ".git"
    original = gitfile.read_bytes()
    gitfile.write_bytes(original + b"\n")
    try:
        assert git("rev-parse", "HEAD", cwd=trees[0]) == git("rev-parse", "HEAD")
        assert record(outputs(case.run("build", "--json", "same.js", cwd=trees[0]), 0, 1)[0]) == paths[0]
    finally:
        gitfile.write_bytes(original)
    dirty = trees[0] / "message"
    stamp = dirty.stat()
    dirty.write_text("two\n")
    os.utime(dirty, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    assert (dirty.stat().st_size, dirty.stat().st_mtime_ns) == (stamp.st_size, stamp.st_mtime_ns)
    rebuild = case.start("build", "--json", "same.js", cwd=trees[0])
    case.wait("dirty edit started a new sandbox", lambda: case.markers("start") == {"same": 2})
    case.release("same")
    changed, = outputs(case.finish(rebuild)[0], 1, 0)
    assert record(changed) != paths[0] and (changed / "message").read_text() == "two\n"
    assert case.markers("start") == {"same": 2}
    dirty.write_text("one\n")
    os.utime(dirty, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    print("single-flight: 1 execution and 3 verified reuses, identical v5 IDs, .git ignored, dirty edit rebuilt")


def bounded_parallelism():
    case = Scenario("bounded-parallelism")
    expected, = outputs(case.run("build", "--json", "warm.js"), 1, 0)
    slow_calls = [case.start("build", "--json", f"independent-{i}.js", cwd=tree) for i, tree in enumerate(trees)]
    case.wait("both CPU slots occupied", lambda: len(case.markers("start")) >= 2)
    running = set(case.markers("start"))
    assert len(running) == 2 and not case.markers("end"), running
    for i in range(2):
        assert not try_lock(case.home / "locks" / f"local-slot-{i}"), i
    case.wait("two callers queued for CPU capacity",
              lambda: sum("local CPU capacity" in case.stderr(p) for p in slow_calls) == 2)

    started = time.monotonic()
    fast = [case.start(verb, "--json", *args) for verb, args in (("build", ["warm.js"]), ("plan", ["warm.js"]), ("list", []))]
    hit, plan, listing = case.finish(*fast, timeout=5)
    latency = time.monotonic() - started
    assert set(case.markers("end")).isdisjoint(running), case.markers("end")
    assert outputs(hit, 0, 1) == [expected] and len(json.loads(plan)["steps"]) == 1 and json.loads(listing) == []
    assert "waiting " not in case.stderr(fast[0]) and " · waited " not in case.stderr(fast[0])

    attempts = {f"independent-{i}": 1 for i in range(4)}
    for name in running:
        case.release(name)
    case.wait("every queued caller made progress", lambda: case.markers("start") == attempts)
    for name in attempts.keys() - running:
        case.release(name)
    results = [outputs(raw, 1, 0)[0] for raw in case.finish(*slow_calls)]
    assert case.markers("start") == attempts and case.markers("end") == attempts
    assert sum("local CPU capacity" in case.stderr(p) and " · waited " in case.stderr(p) for p in slow_calls) == 2
    elapsed, serial = peak_overlap(results, 2)
    assert elapsed < serial, (elapsed, serial)
    print(f"shared cap: all 4 completed, peak 2, {elapsed:.2f}s vs {serial:.2f}s of sandbox time")
    print(f"warm build, plan and list: all completed in {latency:.3f}s with both CPU slots occupied")

    pair = case.run("build", "--local-jobs", "2", "--json", "pair.js", THORN_CORES="2", THORN_LOCAL_JOBS="1")
    elapsed, serial = peak_overlap(outputs(pair, 2, 0), 2)
    assert elapsed < serial and case.markers("start") == {**attempts, "pair-left": 1, "pair-right": 1}
    print(f"{platform}: two sandbox intervals overlapped within one invocation ({elapsed:.2f}s)")


def recover_owner():
    case = Scenario("recover-owner", THORN_LOCAL_JOBS="1")
    owner = case.start("build", "--json", "crash.js", cwd=trees[0])
    case.wait("owner in sandbox", lambda: case.markers("start") == {"crash": 1})
    abandoned = case.gates("crash")
    waiter = case.start("build", "--json", "crash.js", cwd=trees[1])
    case.wait("follower waiting on owner", lambda: "another build of this step" in case.stderr(waiter))
    assert owner.poll() is None and not case.markers("end") and not list((case.home / "store").iterdir())
    owner.kill()
    case.finish(owner, codes=(-signal.SIGKILL,))
    case.wait("waiter started its recovery sandbox", lambda: case.markers("start") == {"crash": 2})
    case.release("crash", previous=abandoned)
    recovered, = outputs(case.finish(waiter)[0], 1, 0)
    assert case.markers("start") == {"crash": 2} and case.markers("end") == {"crash": 1}
    assert list((case.home / "store").iterdir()) == [record(recovered)]
    assert outputs(case.run("build", "--json", "crash.js"), 0, 1) == [recovered]
    for pattern in ("flight-*", "store-*", "local-slot-*", "local-active"):
        paths = list((case.home / "locks").glob(pattern))
        assert paths and all(try_lock(path) for path in paths), paths
    assert try_lock(case.home / "lock")
    assert list((case.home / "tmp").glob("run-*")), "missing killed owner's workspace"
    json.loads(case.run("gc", "--apply", "--json"))
    assert not list((case.home / "tmp").iterdir())
    print("SIGKILL: waiting caller rebuilt, verified reuse passed, locks released and scratch swept")


def profile_and_project_lock(slots):
    case = Scenario("profile-and-lock")
    project = case.directory / "project"
    project.mkdir()
    names = ("install-left", "install-right")
    for name in names:
        package = registry / name
        package.mkdir()
        script = f'''mkdir "$out/bin"
            printf '%s\\n' '#!/bin/sh' 'printf "%s\\n" {name} "$@"' > "$out/bin/{name}"
            chmod +x "$out/bin/{name}"'''
        (package / "default.js").write_text("export default " + slow(name, 1, script, held=True, version="1.0.0"))
        (registry / ".index" / f"{name}.json").write_text('{"versions":["1.0.0"],"fixed":true}')
        (package / "package.json").write_text('{"description":"Concurrency fixture","build":"source","license":"MIT"}')
        recipe(project, name, f'thorn.import("{name}")')
    recipe(project, "project", *(f'thorn.import("{name}")' for name in names))
    installs = [case.start("install", "--json", name) for name in names]
    case.wait("install sandboxes running", lambda: len(case.markers("start")) == slots)
    released = set()
    while len(released) < len(names):
        case.wait("next install ready", lambda: set(case.markers("start")) - released)
        name = next(iter(set(case.markers("start")) - released))
        case.release(name)
        released.add(name)
    assert [json.loads(raw)[0]["current"] for raw in case.finish(*installs)] == [f"{name}@1.0.0" for name in names]
    entries = json.loads(case.run("list", "--json"))
    assert {entry["name"] for entry in entries} == set(names), entries
    assert case.markers("start") == {name: 1 for name in names}
    peak_overlap([Path(entry["path"]) for entry in entries], slots)
    for name in names:
        command = case.user / ".local" / "bin" / name
        assert subprocess.check_output([command], text=True, timeout=5) == f"{name}\n"

    # Freeze resolution after both writers captured the same lock generation.
    case.run("lock", "--json", cwd=project)
    receipt, = (case.home / "locks").glob("runtime-*.sha256")
    with receipt.with_suffix("").open("rb") as gate:
        fcntl.flock(gate, fcntl.LOCK_EX)
        updates = [case.start("lock", "--json", f"{name}.js", cwd=project) for name in names]
        case.wait("both lock writers captured the original", lambda: all("runtime lock" in case.stderr(p) for p in updates))
    replies = [json.loads(raw) for raw in case.finish(*updates, codes=(0, 1))]
    assert sorted(p.returncode for p in updates) == [0, 1], replies
    winner = next(i for i, p in enumerate(updates) if p.returncode == 0)
    assert replies[winner]["changed"] and not replies[winner]["created"], replies
    loser = replies[1 - winner]
    assert loser["kind"] == "Integrity" and "changed during resolution" in loser["message"], replies
    lock = project / "thorn.lock"
    before = lock.read_bytes()
    data = json.loads(before)
    assert data["version"] == 1 and set(data["packages"]) == {f"root:{names[winner]}"}, data
    assert not json.loads(case.run("lock", "--json", f"{names[winner]}.js", cwd=project))["changed"]
    assert lock.read_bytes() == before

    # Exercise a real child alongside the Blood parser tests.
    direct = case.start("run", "--local-jobs", "2", names[0], "--json", "--local-jobs", "child")
    assert case.finish(direct)[0].splitlines() == [names[0], "--json", "--local-jobs", "child"]
    assert not case.stderr(direct), case.stderr(direct)
    explicit = case.run("run", names[0], "--local-jobs", "2", "--", names[0], "--local-jobs", "child", "--json")
    assert explicit.splitlines() == [names[0], "--local-jobs", "child", "--json"]
    error = json.loads(case.run("build", "--local-jobs", "--json", codes=(2,)))
    assert error["kind"] == "Usage" and "--local-jobs" in error["message"]
    print("profile and project lock: both installs retained, stale lock update rejected, argv preserved")


def gc_live_outputs():
    case = Scenario("live-output-gc")
    project = case.directory / "project"
    project.mkdir()
    script = r'''
        mkdir "$out/bin"
        printf '%s\n' '#!/bin/sh' 'echo ready' 'read line' "cat \"$MESSAGE\"" > "$out/bin/lease-probe"
        chmod +x "$out/bin/lease-probe"
    '''
    data = action("data", 'echo leased > "$out/message"')
    (project / "project.js").write_text(
        f'const data = {data}\nexport default thorn.build({{name: "lease-probe", '
        f'env: {{ MESSAGE: data.path("message") }}, script: {json.dumps(script)} }})\n'
    )
    root, = outputs(case.run("build", "--json", cwd=project), 2, 0)
    app = record(root)
    dependency, = json.loads((app / "references").read_text())
    live = {app, record(app.with_name(dependency) / "files" / "out")}
    dead = record(outputs(case.run("build", "--json", "warm.js"), 1, 0)[0])
    launches = [case.start("run", "--", "lease-probe", stdin=True, cwd=project, THORN_VERBOSE=verbose)
                for verbose in ("0", "1")]
    case.wait("both prepared commands running", lambda: all(case.stdout(p) == "ready\n" for p in launches))
    for index, p in enumerate(launches):
        gc = case.start("gc", "--apply", "--json")
        collected = json.loads(case.finish(gc)[0])
        assert not dead.exists() and all(path.is_dir() for path in live), collected
        if index == 0:
            assert dead.name in collected, collected
        assert p.poll() is None
        p.stdin.write(b"go\n")
        p.stdin.close()
        assert case.finish(p)[0] == "ready\nleased\n"
    collected = json.loads(case.run("gc", "--apply", "--json"))
    assert {path.name for path in live} <= set(collected) and not list((case.home / "leases").iterdir())
    print("live-output GC: active launch and environment closures survived, dead records collected")


def same_home_peer():
    case = Scenario("peer-loopback", THORN_OFFLINE="0", THORN_LOCAL_JOBS="1")
    config = case.directory / "peers.json"
    peer = {
        "name": "loopback", "platform": platform, "allow_private": True,
        "process": {"program": str(thorn), "args": ["serve", "--max-jobs", "1", "--local-jobs", "1"],
                    "env": [f"{key}={value}" for key, value in case.env.items()]},
    }
    config.write_text(json.dumps({"version": 1, "default": ["loopback"], "peers": [peer]}))
    remote = case.start("build", "--prefer-peer", "--json", "peer.js", cwd=trees[0], THORN_PEERS_CONFIG=str(config))
    case.wait("same-home peer executing", lambda: case.markers("start") == {"peer": 1})
    assert any(path.parent.name == "work" for path in case.logs), case.stderr(remote)
    local = case.start("build", "--no-peers", "--json", "peer.js", cwd=trees[1])
    case.wait("local caller waiting on the peer flight", lambda: "another build of this step" in case.stderr(local))
    assert remote.poll() is None
    case.release("peer")
    produced, reused = case.finish(remote, local)
    assert record(outputs(produced, 1, 0)[0]) == record(outputs(reused, 0, 1)[0])
    assert "via loopback" in case.stderr(remote), case.stderr(remote)
    assert case.markers("start") == {"peer": 1} and case.markers("end") == {"peer": 1}
    print("same-home THP1 loopback: peer executed once, concurrent local caller verified reuse")


def warm_sources():
    case = Scenario("warm-sources")
    cold = outputs(case.run("build", "--json", "source-sharing.js"), 3, 0)
    snapshot, = (case.home / "source-trees").iterdir()
    assert all(json.loads((record(out) / "identity.json").read_bytes())["source"] == snapshot.name for out in cold)
    assert (snapshot / "message").read_text() == "one\n" and not (snapshot / ".git").exists()
    subprocess.run(["chmod", "-R", "u+w", snapshot], check=True, timeout=5)
    shutil.rmtree(snapshot)
    with (case.home / "locks" / f"source-{snapshot.name}").open("rb") as gate:
        fcntl.flock(gate, fcntl.LOCK_EX)
        hit = case.start("build", "--json", "source-sharing.js", cwd=trees[3])
        assert outputs(case.finish(hit)[0], 0, 3) == cold
        assert not list((case.home / "source-trees").iterdir())
    print("warm source check: 3 linked-worktree reuses with no staged source tree")


try:
    cpus = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else os.cpu_count()
    slots = min(cpus or 1, 2)
    prepare_worktrees()
    single_flight()
    if slots == 2:
        bounded_parallelism()
    else:
        print("skipping two-slot overlap cases on a single CPU")
    recover_owner()
    profile_and_project_lock(slots)
    gc_live_outputs()
    same_home_peer()
    warm_sources()
finally:
    for case in scenarios:
        case.close()
PY
