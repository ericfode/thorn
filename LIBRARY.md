# Embed Thorn in a Blood application

The [`thorn` package](src/api.blood) owns package operations. The [CLI](cli)
is one consumer. Your program can use the same engine without a Thorn executable,
a shell command, or a parser for CLI output.

## Build the example

Use the [maintainer build dependencies](README.md#working-on-thorn), including
the Blood release pinned in `thorn.lock` and access to the pinned regex source. From the Thorn checkout:

```sh
mkdir -p .cache
work=$(mktemp -d "$PWD/.cache/consumer.XXXXXXXX")
cp -R examples/embed/{app,workspace.blood} "$work/"
./build.sh --library "$work/thorn"
cd "$work"
./thorn/build-app demo.main demo
env -i PATH=/empty ./demo "$PWD/data"
```

This compiles the app, Thorn and its dependencies together. The local SDK
contains Blood packages, native objects, the embedded registry and runtime,
and a link driver. There's no CLI entry point or CLI adapter in it. Distribute
the application with the applicable [third-party notices](THIRD_PARTY.md), not the SDK.

To use your own workspace, include `thorn/src`, `thorn/psychoscript` and
`thorn/pkg/*` as members; declare the `thorn` dependency with the capabilities
in [the example manifest](examples/embed/app/package.blood). Build on the
target platform. The Mac link step also uses the installed Homebrew libraries
listed in [MACOS.md](MACOS.md).

## Host contract

[The example](examples/embed/app/main.blood) is a complete program. Its
application logic looks like this:

```blood
let engine = thorn.open(thorn.Options {
    home: "$dir/store", bin: "$dir/bin",
})?
let target = thorn.Target { packages: ["hello"], directory: dir.clone() }
let plan = engine.plan(target)?
let build = engine.build(target)?
let changes = engine.install(target.packages)?
let env = engine.environment(target)?
defer { env.release() }
let child = env.run(["hello"])?
```

- Provide `thorn.Native`, `std.mem.Arena` and `thorn.Silent` in the entry
  point. Functions using the engine declare `needs { thorn.Machine } fails
  { thorn.Problem }`. To receive progress, replace `thorn.Silent` with your
  own `thorn.Events` layer. See [the independent host test](tests/embedding/main.blood).
- Call `if thorn.helper() is .Some { value } { return value }` before app
  initialization. Thorn starts fresh worker processes and Casket enters the
  sandbox in a helper. Build logs use child-specific streams. A host that
  needs a separate helper can set `Options.helper` to the absolute path of an
  executable implementing the same hook.
- `home` is an absolute data directory. `bin` is required only for profile
  changes. Use a consistent `bin` for each store. `registry` selects a local
  checkout; otherwise `refresh()` fetches `registry_url` and the embedded
  snapshot works before the first refresh. `mirrors`, `github_repo`, `offline`
  and `cache` are explicit options. Only the CLI interprets `THORN_*`.
- `thorn.open` is the only way to make an `Engine`; it checks every option.
- Each build step's outputs are audited before the record is sealed or cached. Linux ELF outputs may link only the standard C runtime ABI, libraries from the step's `requires` outputs, or the hardware, display and audio driver SONAMEs in the recipe's `hostLibs`; macOS outputs may link only Apple system libraries and files inside their own output. An offending build fails with a `BuildFailed` problem.
- `Target` accepts package names or a recipe path. `platform` is empty for
  `thorn.host_platform()` or one of `thorn.platforms()`; `environment` only
  accepts the host platform. `directory` defaults to the current directory; it selects the lockfile location for named requests
  and resolves relative recipe paths. For file targets, the lock lives beside
  the recipe. An empty target discovers `project.js`, `thorn.js` or `package.js`.
  `install` resolves package names independently of the current project's lock.
- An engine is a configuration handle. Ordinary operations share a home
  barrier. Per-resource locks serialize publication, profile edits and
  project lockfile commits. Same-key requests share execution and verify
  the result. Applying GC takes the home barrier exclusively. Use `lock` to
  pin inputs across operations and `plan` to inspect the graph.
- `Options.cores` is the per-call CPU budget and defaults to one.
  `Options.local_jobs` sets the shared budget for local and incoming peer
  builds and checks in one home, including calls from separate worktrees.
  Zero selects the available host CPUs, which also cap explicit values.
  The CLI accepts `THORN_LOCAL_JOBS` and `--local-jobs N` from 1 to 16.
  The flag takes precedence. Leaving both unset selects zero in the API.
  `THORN_HOME` maps to `Options.home` for CLI callers. Cache hits, resolution
  and peer transfers consume no execution permits. Independent steps use
  spawned worker processes.
  The host owns its signal policy by default.
- `Progress` includes the phase, step and peer information, and messages
  for `Miss` and `Warning`. `Phase.Waiting` reports a `wait_reason` such as
  `flight`, `store`, `local-slot` or `home`. Execution and reuse report a
  step's elapsed wait in `waited_ms`. Events reach the coordinator's
  `thorn.Events` layer. Keep callbacks free of calls into the same store.

## Operations

| Call | Result |
| --- | --- |
| `search(term)`, `info(address)`, `versions(name)` | Listings, selected recipe or delegation, releases and aliases |
| `refresh()` | Registry commit |
| `plan(target)`, `plan.why(name)` | Typed steps, build roots and checks, or paths to a dependency. Planning fetches the plan's Git sources into the store |
| `build(target)` | All named outputs, one primary output per root, built and reused counts |
| `test(target, options)` | Passing check outcomes and passed, executed and reused counts |
| `probe_peer(name)` | `PeerStatus` with the builder fingerprint, protocol, policy, busy slots and optional features |
| `serve(options)` | Serve one THP1 stream until EOF or an error |
| `environment(target)` | Build and ordered executable directories, including runtime tools |
| `launch(target, command)` | Prepare a run command for a host to spawn or replace itself with; named registry requests reuse a revision-keyed warm launch cache |
| `env.default_command(package)` | The command named like the package, or its only command |
| `install(names)`, `sync(target)`, `uninstall(names)` | Profile changes with previous and current selections |
| `list()` | Installed names, versions and output paths |
| `rollback()` | Restore the previous profile; the changes it made |
| `lock(target)`, `update(target, only)` | Lockfile path, change status and version changes; `""` updates all. Both run the plan's [fetch steps](README.md#pin-fetched-dependencies) to pin their outputs |
| `pack(directory, target)`, `restore(location, digest)` | Index digest and record counts |
| `gc(apply)` | Unused record IDs, then other reclaimable paths under `home`; `false` previews, `true` removes |

`info` reports the selected local recipe or the delegated upstream repository, and `platforms` lists any platforms a registry package restricts itself to (empty means all). A registry package declares delegation rules in the `delegate` object of its `package.json`; resolution reads that data without running registry scripts.

`Environment.run(args)` returns captured `std.sys.Output` including the
child's exit status, with only the prepared `PATH` in its environment.
Use `Environment.command(args)` to customize a `std.sys.Command` instead.
`Launch` carries the build result, directories and resolved command name for
hosts that spawn or replace themselves; pass an empty command to select the
default command of the first package. Interactive shell and process replacement
are CLI decisions.

`Environment` and `Launch` hold GC leases for their output closures. Defer
`release()` at acquisition and keep the value until the last child or
other consumer of its paths has finished. Both methods are idempotent
and require `casket.Native`, which is part of `thorn.Machine`. A library
host owns the lease descriptors while its children run.

A `thorn.Problem` contains a message, a `kind` (`Usage`, `NotFound`,
`NotInstalled`, `Offline`, `Unlocked`, `BuildFailed`, `Cancelled`,
`Integrity`, `Io` or `Other`), an optional `hint` and, when available, the
failing step, exit code and tail of the build log. Callers decide what to
display or retry from `kind`, never from the message text.
The optional `thorn.upgrade(offline, allow_downgrade)` operation requires `thorn.UpgradeSys`
and is specific to a receipted direct installation of the Thorn executable.
It never updates an ordinary embedding host.

## Run recipe checks

Recipes export [`thorn.check` declarations](README.md#test-a-project)
beside ordinary build packages. `Plan.roots` and `Plan.checks` hold
separate lists of step indices in the same plan. `build` and activation
select ordinary roots. `lock` and `update` cover the inputs of both.

```blood
let target = thorn.Target { recipe: "./project.js", directory: dir.clone() }
let result = engine.test(target, thorn.TestOptions { checks: ["unit"], logs: true })?
let json = std.json.encode(result)
```

`TestOptions.checks` defaults to all exported checks. Repeated selectors
run once in export order. Unknown selectors and recipes with no exported
checks return `NotFound`. `logs` defaults to false. Each `CheckOutcome`
includes `name`, `id`, the canonical `digest`, `status` (`"passed"`) and
`reused`. Encoding the `TestResult` omits an empty `output` field. Its
`passed`, `executed` and `reused` counts cover checks only. Executing a
check on a peer counts as execution.

The check ID commits to each direct input's ID, slot and canonical digest
of the whole dependency. On success the harness writes `out/check.json`
and `out/output.txt`, which holds merged stdout and stderr with runner
paths normalized and a 1 MiB limit. `logs: true` returns that transcript
from a verified record. A check that exits nonzero returns a `BuildFailed`
with its step, exit code and diagnostic tail. Successful checks that
finished before the failure may already have been cached.

Set `fresh: true` to rerun selected checks on the local builder while
reusing inputs through ordinary caching. Foreign `runsOn` checks return
`Usage`. An identical rerun keeps the existing receipt and counts as
execution. A different canonical digest returns `Integrity` and
preserves the existing valid record.

A recipe can use `source: { path: ".", exclude: [".cache-local", "*.tmp"] }`
on a build or a check. The plan exposes the path as `Source.local` and
the sorted patterns as `Source.exclude`. Empty exclusions are omitted
from JSON. The same [matching rules](README.md#filter-a-local-source)
govern the source digest and the staged directory. `Plan.checks` is also
omitted from JSON when empty.

## Peer builders and caches

Pass an ordered list of [`thorn.Peer` values](src/peers.blood) to `open`.
The list defaults to empty. The host owns configuration and authentication.
Use `thorn.validate_peers(peers)?` to check aliases, endpoints, pins and job
limits without opening a store. `open` validates the selected peers again.

```blood
let peer = thorn.Peer {
    name: "linux-box", platform: "linux-amd64", max_jobs: 2,
    endpoint: .Ssh { destination: "spacebase-build" },
}
let engine = thorn.open(thorn.Options {
    home: home.clone(), cores: 2, peers: [peer],
})?
let status = engine.probe_peer("linux-box")?
let result = engine.pack(cache, thorn.Target {
    packages: ["coreutils"], platform: status.builder.platform.clone(),
})?
```

`Ssh` uses strict host key checking, batch mode, no TTY and no forwarding.
Set `known_hosts` to a literal absolute file to override `UserKnownHostsFile`
or leave it empty to use a pinned SSH alias.
An empty `command` runs `thorn serve`. A custom vector of simple command
words can select an embedding host. Keep the remote account and store
dedicated to authorized clients. A forced command can restrict that account
to serving. For a subprocess, use `.Process { program, args, env }` with
an absolute executable and a complete vector of `KEY=VALUE` strings.
The child receives only that environment.

The coordinator resolves the recipe, owns the lockfile and computes v5 keys
from the actual builder's policy and script runtime. A `Peer.pin` can require
an exact `PeerBuilder`. The engine remembers successful handshakes by name,
platform and endpoint. Offline foreign builds need that saved fingerprint
or a pin, as well as the required records or inputs. `offline` disables
outgoing peer connections. `cache: false` disables only the signed global cache.

Thorn checks the local store, permitted peers and eligible signed cache
entries before execution. Set `prefer_peer: true` to offload compatible
native steps too. A foreign `runsOn` requires a matching executor for a miss.
`cores` bounds simultaneous jobs. The lower of the configured and advertised
`max_jobs` limits a peer. Each limit must be between 1 and 16. Transfer events
carry `peer`, `sent_bytes` and `received_bytes` for each binary payload.
`PeerLog` carries a bounded log tail for ordinary builds. Successful check
output comes from the verified receipt when `logs: true`. An ambiguous disconnect
triggers a check for a published result. Thorn never blindly resubmits it.

The optional `PeerStatus.features` advertises `thorn-check-v1` for remote
checks and `source-exclude-v1` for filtered sources. Compatibility
requires the features used by the action. The peer verifies the input
digest commitment for submitted checks against the verified input records.

Treat each peer as a trusted producer. Before executing a step, the server
checks the supplied input digests against its store. For cache hits the
client checks the requested identity (including input IDs), the blob and
canonical tree digests, and runtime references. These checks cannot prove
that the producer followed the recipe. Peer records carry no public cache
signature. Set `allow_private` only when the peer may receive resolved
project or delegated actions, Git or local snapshots, private inputs and
their derived records. The default also withholds their inventory IDs.
Check receipts and transcripts are derived records, and a supplied
passing result is only as trustworthy as its producer. Logs persist
with each successful receipt even if the host requests only the outcome.
Setting `Options.registry` alone does not make a registry private. A client with
`cache_only` set only reads. Both sides must enable `allow_network` for
peer downloads or network-enabled actions.

### Serving from an embedding host

After the usual `thorn.helper()` hook, enter the serving branch before any
UI output. Reserve stdin and stdout for framed RPC and use stderr for
host diagnostics. The engine provides `thorn.Silent` inside `serve`.

```blood
let engine = thorn.open(thorn.Options { home: server_home.clone() })?
engine.serve(thorn.ServeOptions { max_jobs: 2 })?
```

Start one process per connection. Processes serving the same store share
`ServeOptions.max_jobs` slots and use the same CPU permit pool as local
builds. Configure the same `max_jobs` on every server process. Active
requests share the home barrier and use per-record and per-source locks.
Idle connections leave GC admission open. `ServeOptions.cache_only` allows only handshake, inventory and
record reads. Every client with read access can request any record in that
store. Writable clients can also submit commands and publish input records
for other clients to reuse. Isolate stores across trust boundaries. The
server executes resolved actions directly and never evaluates caller
JavaScript or dispatches to another peer.

`build` and `restore` can retain outputs whose builder or target differs
from the host. Those records keep their canonical bytes in `files/` with
a separate `canonical-only` marker. Use `pack` for a complete v3 index,
including build inputs. A compatible host restores the runtime closure
and relocates it locally. Launch, environment and profile operations
reject incompatible roots, including ones selected through recipe imports.
