# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Version numbers track `SCRIPT_VERSION` in `openclaw-vm.sh`.

## [1.7.1] - 2026-12-02

Fixes from a review of the public issue trackers of OpenClaw, Proxmox VE and
NodeSource for anything that affects this script.

### Fixed

- **Changing the VM's network in Proxmox re-ran first-boot setup.** Proxmox
  computes the cloud-init instance-id from the user-data *and* the network
  settings (qemu-server `Cloudinit.pm`; [Proxmox bug
  1739](https://bugzilla.proxmox.com/show_bug.cgi?id=1739), open). Any later
  IP or DNS change in the Cloud-Init tab therefore made the next boot a "new
  instance", and cloud-init re-ran every first-boot step: the `openclaw`
  password went back to the original console password (expired again), the
  setup script reinstalled the OpenClaw version from creation day, and new SSH
  host keys were generated. After a successful setup the VM now sets
  cloud-init's `manual_cache_clean: true`, so cloud-init trusts its cached
  instance instead of re-checking the id. Trade-off: Cloud-Init tab changes no
  longer apply after setup; change networking inside the VM (netplan). The
  setting is written last, so a setup that failed part-way still retries.
- **A NodeSource outage could install the wrong Node, quietly.** NodeSource's
  setup script exits 0 even when it cannot reach its repo
  ([nodesource/distributions#1968](https://github.com/nodesource/distributions/issues/1968),
  open). `apt-get install nodejs` then installs Ubuntu's own Node — Node 18 on
  noble, which failed the capability probe with a message blaming `--node`;
  on a newer Ubuntu a distro Node could even pass and be used. The script now
  checks that `/usr/bin/node` is the requested major after a NodeSource
  install and names the real cause if not.

### Documentation

- Troubleshooting for onboarding reporting that the gateway "did not become
  reachable": on small or busy VMs the first start can outlast onboarding's
  wait ([openclaw/openclaw#200672](https://github.com/openclaw/openclaw/issues/200672),
  open), and the gateway usually comes up anyway. OpenClaw 2026.12.1 sizes the
  gateway heap at 2048 MiB, capped at 75% of RAM (`src/daemon/gateway-heap.ts`),
  which is why the script recommends at least 4 GB.
- The ARM note mentions Proxmox's harmless "failed querying supported kvm
  flags" warning on ARM nodes ([Proxmox bug
  7981](https://bugzilla.proxmox.com/show_bug.cgi?id=7981), patch pending).

### Reviewed, no change needed

- The `--skip-daemon` Bun onboarding from 1.7.0 matches an open OpenClaw bug:
  CLI commands fail outright while another process holds the state database
  for maintenance ([openclaw/openclaw#196718](https://github.com/openclaw/openclaw/issues/196718)).
- Converted ("release launcher") installs: re-running `gateway install` after
  `openclaw update` bypasses the launcher
  ([openclaw/openclaw#204516](https://github.com/openclaw/openclaw/issues/204516)).
  The script's pinning command runs only at first setup, before any update.
- `gateway install` ignoring `--port`/`--token` on an installed service
  ([openclaw/openclaw#202002](https://github.com/openclaw/openclaw/issues/202002)):
  the script passes `--force`, and `--runtime-path` triggers a refresh anyway.
- `pvesh get /cluster/nextid` returning an ID whose disk name is still being
  wiped (Proxmox bug 7369), or the same ID to concurrent callers (Proxmox bug
  7553): the script never guesses disk names, and its cleanup only ever
  destroys a VM that its own `qm create` made.
- Fixed upstream before 2026.12.1, or not applicable to this setup: the
  systemd "different PID namespace" restart loop
  ([openclaw/openclaw#188424](https://github.com/openclaw/openclaw/issues/188424)),
  `npm install -g` targeting another Node's prefix
  ([openclaw/openclaw#186898](https://github.com/openclaw/openclaw/issues/186898);
  the VM has a single Node), and the installer's Node floor
  ([openclaw/openclaw#187519](https://github.com/openclaw/openclaw/issues/187519)).

### Tested

- The cloud-init freeze, against cloud-init 26.2's own code (`Init.fetch()` as
  `cloudinit/cmd/main.py` calls it) in a sandbox with a NoCloud seed: after the
  instance-id changes from A to B, an unfrozen VM is treated as a new instance
  (bug 1739 reproduced); with `manual_cache_clean: true` it is restored from
  cache, keeps id A, and is not a new instance. Not tested on a real VM boot.
- The NodeSource check: the requested major passes; Ubuntu's Node 18, a
  different major, and no Node at all each fail with the new message.
- shellcheck v0.10.0: still only the 34 SC2317 trap-function notes.

## [1.7.0] - 2026-12-02

Brings the script up to date with OpenClaw 2026.12.1 (from 2026.9.4, about 36
releases) and Proxmox VE 9.3.1. Most of what the script relies on was
unchanged; the Bun support, a few messages, and ARM hosts were not.

### Added

- **ARM (arm64) Proxmox hosts.** Proxmox VE 9.2 added official arm64 support,
  and the script used to download the amd64 image unconditionally. It now
  checks the host's architecture before anything is downloaded and, on arm64,
  creates the VM the way the PVE 9.3 docs and the qemu-server source require:
  the arm64 Ubuntu image; no `--machine q35` (an x86 chipset — qm's default for
  arm64 is `virt`); `--bios ovmf` with an EFI vars disk (SeaBIOS is x86-only);
  and the cloud-init drive on `scsi1`, because `virt` has no IDE controller and
  a VM with `ide2` would not start. x86 hosts get exactly the same VM as before.
  Other architectures are refused with a clear message.

### Changed

- **`--runtime bun` now installs OpenClaw's own build of Bun** instead of stock
  Bun from bun.sh. OpenClaw 2026.12.1 accepts only its pinned Bun fork or the
  newest stable Bun, and rejects older stock Bun outright. A stock install
  would therefore stop working at the next Bun release, and per OpenClaw's docs
  only the fork carries the full fix for the October 2026 eMudhra certificate
  incident. The fork is installed the way OpenClaw's own installer does it: the
  pin is read from the OpenClaw package just installed, the archive and the
  extracted binary are both checked against its SHA-256 values before anything
  runs, and only the pinned entry is extracted. It goes to `/opt/openclaw-bun`
  and is linked as `/usr/local/bin/bun`.
- **The Bun onboarding instructions now pin the gateway to the exact Bun
  chosen**, with `openclaw gateway install --runtime bun --runtime-path <bun>
  --force` (the command OpenClaw's docs recommend), so a different Bun elsewhere
  on the system can't be picked. Onboarding now runs with `--skip-daemon` so
  that this command is what creates the service. Found in live testing: with
  `--install-daemon`, onboarding starts the gateway immediately, the gateway
  locks its database for first-start maintenance, and the pinning command run
  right after it fails ("undergoing offline maintenance").
- **The downloaded image is deleted as soon as it is imported**, instead of
  when the script exits. The script still has the whole guest setup wait ahead
  of it at that point, and on a node whose `/tmp` is a RAM-backed tmpfs (an
  option on Debian 13, which PVE 9 is based on) the ~700 MB image would have
  stayed in host memory next to the running VM.
- **A tmpfs `/tmp` is now detected** and reported before the download, with
  `TMPDIR=/var/tmp` (disk-backed on Debian) as the alternative.
- The log now records the Proxmox version and host architecture, for bug
  reports.
- The guest status line records the chosen Bun path (`bun=`) and OpenClaw's
  Node security warning (`nodesec=warn`). Both are parsed on the host by strict
  pattern match only; an injection attempt in the path falls back to the
  default.

### Fixed

- **An older Bun already on the image could be chosen and then fail.** Under
  `--runtime auto`, a Bun passed the SQLite capability probe and was used for
  the gateway — but OpenClaw 2026.12.1 then refuses stock Bun older than 1.4.4
  ("openclaw requires Bun 1.4.4 or newer"). Verified with stock Bun 1.4.2: it
  passes the probe, and OpenClaw rejects it. Every Bun is now also checked by
  asking the installed OpenClaw, using `openclaw config file`: a real command
  (unlike `--version`, which OpenClaw exempts from its runtime checks), with no
  side effects, exiting 0 or 1. That reads OpenClaw's live rule instead of
  copying a version number.
- **OpenClaw's new Node security warning was ignored.** 2026.12.1 warns when
  Node is below 24.22.1 / 26.12.1 (the eMudhra incident). A fresh VM gets a
  current Node from NodeSource and never triggers it, but a reused older Node
  could. It is now printed in the provision log and shown in the summary.
- **The README quoted error text that no longer exists.** The Control UI's
  "Could not connect" screen and "Raw error" control are gone; on plain HTTP it
  now says "This browser could not create its device key. Open this Gateway
  over HTTPS or localhost." The README quotes the current text, and the outdated
  screenshot was removed. The underlying rule is unchanged — confirmed in the
  gateway's own code.
- Stale comments: the Node 26 note (26 became LTS in October 2026; OpenClaw's
  installer still provisions 24 on Linux, so the default stays 24), and the
  NodeSource majors note (NodeSource now publishes `setup_27.x`, but Node 27 is
  pre-release and deliberately not offered).

### Verified unchanged in 2026.12.1

- `engines.node` (`>=24.16.0 <25 || >=26.1.0`), the `openclaw --version` output
  format, and the "unsupported Node" diagnostic the post-install check uses.
- Every command and flag the script and README use, including
  `onboard --install-daemon --gateway-token --daemon-runtime --skip-ui`,
  `gateway status --require-rpc`, `gateway auth-token --show`,
  `dashboard --no-open`, `doctor --lint`, and `models auth login`.
- `--gateway-token` is honored (token stored verbatim, `mode: token`,
  `bind: loopback`), and the unit is still `openclaw-gateway.service`.
- The upstream build-tool set (`build-essential python3 make g++ cmake`).
- **Live:** onboarding installed the service, the gateway started on
  localhost only, and `gateway status --require-rpc` exited 0 — run on a
  systemd user session and fully cleaned up afterwards.

### Verified unchanged in Proxmox VE 9.3.1

Checked against the PVE 9.0–9.3 release notes and known issues, the qemu-server
source, and the qm chapter of the PVE 9.3 docs:

- `qm importdisk` is still a registered alias of `qm disk import`, so the
  command works on PVE 7, 8 and 9 alike.
- `qm create` options, `--cicustom` snippets, `--agent enabled=1`,
  `pvesh get /cluster/nextid`, and the `pvesm status` columns the storage
  checks parse.
- Behavior to know about, with no change needed: since PVE 9.0 a VirtIO NIC
  with no MTU set inherits the bridge's MTU (it used to be 1500), and PVE 9.3's
  new "unique" next-free-ID setting only changes which VMID is suggested. The
  script runs as root, so 9.3's tighter permission checks on cloud-init options
  don't affect it.

### Not adopted

- **Bun-only installs.** OpenClaw can now run without Node, via a Bun launcher.
  This script still installs Node: it is OpenClaw's default and recommended
  runtime, and it is what installs OpenClaw here.
- **The `standalone` daemon runtime.** It is a build-from-source packaging mode,
  not something an npm-based provisioner can use.

### Tested

- 16-scenario run of the shipped guest code in a Node-free sandbox. The Bun
  admission scenarios ran against the **real OpenClaw 2026.12.1 package**;
  scenarios that needed a Bun OpenClaw accepts used a small stand-in package.
  The fork download was simulated with a locally built archive and pin, so the
  checksum checks ran for real, including tampered-archive and
  tampered-binary cases (both stop before anything runs). 16/16 pass.
- The summary renders correctly, within 80 columns, for every status and
  runtime combination.
- Host side, with stubbed `qm`/`pvesh`/`pvesm`: the real script run as an x86
  host, an arm64 host and an unsupported one. x86 produces exactly the previous
  `qm` calls; arm64 produces the arm64 image URL, `--bios ovmf --efidisk0`, no
  `--machine`, and `--scsi1 <storage>:cloudinit`; the unsupported host stops
  before downloading. The staged image is gone right after the import in both
  runs, and the tmpfs notice fires on a real tmpfs `/tmp`.
- shellcheck v0.10.0 re-run after all changes: still only the 34 SC2317
  trap-function notes.
- **Live, with the real OpenClaw Bun fork** (OpenClaw 2026.12.1, fork tag
  `openclaw-v1.4.4-20261026-191755ec11-webkit-b82bc917e9`): the shipped guest
  code, unmodified and at its real paths, downloaded the fork, matched both
  checksums against the pin, passed the capability probe and OpenClaw's own
  admission check, and installed `/opt/openclaw-bun/bin/bun` linked as
  `/usr/local/bin/bun`. Then, as a lingering non-root user, the summary's exact
  Bun commands: onboarding, the pinned `gateway install`, `systemctl --user
  enable --now`, and `gateway status --require-rpc` (exit 0). The service's
  `ExecStart` is `/usr/local/bin/bun`, the running process is the fork binary,
  the gateway listens on localhost only, and the pre-generated token is the one
  in use. Onboarding was run non-interactively; the user and all files were
  removed afterwards.
- **Not tested:** an arm64 host, the interactive onboarding wizard with
  `--skip-daemon`, and any of this on Proxmox hardware.

## [1.6.0] - 2026-09-16

Runtime detection, and an opt-in Bun-hosted gateway. Building it overturned
the premise it started from — a claim made in conversation, never shipped in
these docs, that OpenClaw can run on Bun with no Node present. Verified in a
genuinely Node-free sandbox against OpenClaw 2026.9.4, it cannot, so the
feature is built around what is actually true.

### Added

- **`--runtime <auto|node|bun>`** (default `auto`). Node is installed or
  reused in **every** mode; the flag chooses what the gateway runs on.
  - `auto` reuses a usable Node already on the image instead of installing one
    from NodeSource, and runs the gateway on Bun only if a usable Bun was
    already present.
  - `bun` installs Bun if needed and runs the gateway on it; the onboarding
    instructions gain `--daemon-runtime bun`.
  - `node` never uses Bun.

  On a fresh Ubuntu cloud image `auto` behaves exactly as before: the
  `resolute` and `noble` package manifests contain no JavaScript runtime, so
  there is nothing to detect. Detection only changes behaviour on a customized
  image. An explicit `--node <major>` is never swapped for a different Node
  already present.
- **Every candidate runtime goes through the v1.5.0 capability probe** — an
  existing Node, the Node that gets installed, an existing Bun, the Bun that
  gets installed. The probe is now defined once and reports "Bun x.y.z" or
  "Node x.y.z" correctly, and a runtime without `node:sqlite` at all gets a
  clean message instead of a stack trace.
- **Bun is installed to `/opt/bun` and linked as `/usr/local/bin/bun`.** Bun's
  installer runs `unzip -o` and `rm -r` inside its target `bin` directory, so
  pointing it at `/usr/local` would operate inside the shared
  `/usr/local/bin`. `/usr/local/bin/bun` is also one of the fixed paths
  OpenClaw's `buildBunCandidates` checks when installing a Bun-hosted gateway —
  which matters, because under cloud-init (`SHELL=/bin/sh`) the installer does
  not add Bun to anyone's `PATH`; it only prints advice. Verified: the
  installer writes nothing outside `$BUN_INSTALL`.
- An existing Node is reused only if it passes the probe **and** has `npm`
  alongside it. After a NodeSource install, the binary that will actually run
  is probed again — a failing `node` earlier on `PATH` shadows `/usr/bin/node`,
  and now fails with a message that says so.
- Under `--runtime bun`, a broken existing Bun is a hard failure rather than
  grounds to install a second copy: OpenClaw checks `~/.bun/bin/bun` before
  `PATH`, so it could keep choosing the broken one.

### Why Bun cannot replace Node

Tested with no `node` reachable anywhere, via a shadow `PATH` that mirrors
every system binary except the Node ones:

- `bun add -g --trust openclaw@2026.9.4` — the command OpenClaw's own install
  docs give for Bun — exits 1. `--trust` lets OpenClaw's preinstall run, and
  it scans `PATH` for a real `node`, failing closed. Its source explains why: a
  Bun-backed runtime "cannot satisfy the package's Node engine contract".
- Without `--trust` the install succeeds, but OpenClaw writes a
  `.openclaw-lifecycle-pending` marker and its launcher replays the blocked
  lifecycle steps on first run — including that same check. So
  `bun openclaw.mjs` and `bun run --bun openclaw` both fail.
- Deleting the marker would get past it, but that defeats a deliberate upstream
  safety check ("package lifecycle is incomplete") and would break on the next
  release. Not done.

What does work, and was verified live: with Node present,
`openclaw onboard --install-daemon --daemon-runtime bun` writes a service whose
`ExecStart` runs `bun`, the gateway process's executable is Bun, it listens on
`127.0.0.1:18789`, and `openclaw gateway status --require-rpc` exits 0 with
"Read probe: ok". The test ran against a live systemd user session with a
cleanup trap, and left zero units, processes, or open ports behind.

Node stays the default: OpenClaw's docs call it the primary, recommended
runtime, and note that Bun 1.4.2 can keep SQLite handles and WAL files open
after close.

### Fixed

- **Two friendly failure messages had been unreachable since v1.0.** The
  guest resolved the VM user with
  `USER_HOME="$(getent passwd "$VM_USER" | cut -d: -f6)"` followed by
  `[ -n "$USER_HOME" ] || fail "could not resolve home directory..."`, and
  likewise `USER_GROUP="$(id -gn "$VM_USER")"` with its own `fail`. Under
  `set -euo pipefail`, a failing command substitution in an assignment aborts
  the script on that line, so neither `fail` could ever run; provisioning died
  with only the EXIT trap's generic "exited unexpectedly". Proven both ways in
  isolation (silent exits 2 and 1 before; the intended messages after) and
  fixed with `|| true` inside each substitution.
- The new Bun detection had the same bug on its own `getent` call. It was
  caught by the scenario harness below, before shipping, and is what led to
  finding the two above.
- **The `--node` validation error still cited OpenClaw's abandoned floors**
  (`22.22.3+, 24.15+, or 25.9+`). It now gives the current `24.16+ or 26.1+`.
- The summary box no longer claims Node always came from NodeSource.

### Tested

- **13-scenario matrix running the shipped guest code**, extracted from the
  script rather than copied, in a Node-free sandbox with only `apt-get` and
  `curl` stubbed. The harness refuses to run if any privileged path
  (`/opt/bun`, `/usr/local/bin/bun`, `/var/log`, `PATH`) was not redirected.
  Covers: fresh image; reusing a good Node; replacing a failing Node; a
  failing Node shadowing the install; `auto` picking up an existing Bun; `node`
  ignoring one; installing Bun; refusing a broken Bun; an explicit `--node`
  mismatch; Node without npm; a per-user Bun in `~/.bun/bin`; an invalid
  policy; `auto` ignoring a broken Bun. **13/13 pass.** The first run failed
  9 of them, which is how the pipefail bugs surfaced.
- The host summary renders the correct onboarding command for all four
  combinations of confirmed/unconfirmed status and runtime, all within 80
  columns.
- shellcheck unchanged at 34 SC2317 trap-function notes.
- **Not run on Proxmox hardware.**

## [1.5.0] - 2026-09-13

Research into autodetecting an existing Node/Bun runtime turned up two things
worth acting on immediately, independent of that feature. Both come from
reading OpenClaw's own installer (`install.sh`, 4,219 lines), which solves the
same problems this script does.

### Changed

- **Default Node major is now 24, not 26.** OpenClaw's installer sets
  `NODE_LINUX_DEFAULT_MAJOR=24` with an explicit rationale: *"Linux package
  repositories can publish builds ahead of the Node release line. Provision
  the supported LTS line there so a fresh install never receives a prerelease
  runtime."* Node 26 is the Current line — it does not become LTS until
  October 2026 — and NodeSource always installs the newest patch of whichever
  major you request, so a default of 26 could hand a freshly provisioned VM a
  prerelease runtime. Node 26 is still available via `--node 26`, and upstream
  still recommends it generally; it is just not the right default for an
  unattended Linux provision. This is a behaviour change for anyone relying on
  the default, which is why this is a minor bump.

### Fixed

- **Replaced the hardcoded Node version gate with a capability probe.** The
  pre-install gate encoded `22.22.3+ / 24.15+ / 25.9+` — floors that were
  already stale (upstream moved to `24.16+ / 26.1+` in 2026.9.3), and that
  would accept exactly the Node 22 and 25 builds OpenClaw now refuses. Any
  number hardcoded there is stale on arrival: upstream moved its floor twice
  inside patch releases in eight days, and the floors also conflict with
  `--openclaw-version`, where an older pin legitimately supports older majors.

  The gate is now a behavioural probe lifted from OpenClaw's own installer
  (`node_binary_has_safe_sqlite`): it opens `node:sqlite`, verifies the SQLite
  build is WAL-reset-safe, and round-trips embedded NUL bytes through TEXT,
  BLOB and JSON columns. That is the failure runtimes are actually rejected
  for (nodejs/node#61954 truncates TEXT at the first NUL). Testing behaviour
  rather than version numbers means this gate needs no maintenance when
  upstream moves a floor again.

  Verified to discriminate correctly, as embedded in the script: Node 24.19.0
  passes, Bun 1.4.2 passes, Node 22.23.2 fails with the exact upstream
  diagnostic. It also now runs **before** the OpenClaw install rather than
  after — it only needs `node:sqlite` — so a bad runtime fails in seconds
  instead of after a ~520 MB npm install. Confirmed end to end.

### Notes

- The post-install check from v1.4.6 stays, and is now documented as the
  second of two layers rather than the only one. The probe tests what a
  runtime can *do*, which is version-agnostic; OpenClaw also rejects on pure
  version grounds (`engines` is `>=24.16.0 <25 || >=26.1.0`, so a Node 25 with
  a perfectly good SQLite build passes the probe and is still refused). Only
  OpenClaw knows that verdict for the version actually installed, which is
  what the post-install check asks it.
- `SUPPORTED_NODE_MAJORS` is unchanged at `22 24 25 26`. Those majors remain
  legitimate when pinning an older `--openclaw-version`; the two layers above
  now fail loudly at provision time when a combination genuinely does not
  work, which is better than forbidding it up front.
- One implementation hazard worth recording: writing the probe's `\u0000`
  escape through an editing tool produced **literal NUL bytes** in the script,
  which made git treat it as binary and destroyed the test's meaning. The
  probe now builds those bytes with `String.fromCharCode(0)`, which no editor
  or `sed` pass can mangle.

## [1.4.6] - 2026-09-13

Another routine drift check, three days after v1.4.5. `openclaw@latest` moved
again, from 2026.9.3 to 2026.9.4. This time the finding was in the fix from
the last check, not in OpenClaw's compatibility floor itself.

### Fixed

- **The v1.4.5 fix could be silently bypassed.** OpenClaw 2026.9.4 added a
  "diagnostic exemption": `--version`/`--help`, `gateway status`, and
  `doctor`/`triage`/`update` with certain flags are now allowed to run on a
  Node major OpenClaw does not otherwise support, as long as that Node is new
  enough to execute the diagnostic path itself (`>=22.0.0` with `node:sqlite`
  available). Verified live: with PATH restricted to only an unsupported Node
  22 build (no other Node reachable, so runtime recovery has nothing to find
  either), `openclaw --version` printed a clean version string and exited 0,
  while `openclaw onboard` — a real, non-exempt command — genuinely failed
  with `node:sqlite truncates TEXT at embedded NUL`. v1.4.5's check trusted
  exactly the signal (`--version` succeeding) that this exemption was built to
  make misleading.

  The fix does not try to track OpenClaw's internal exemption list, which is
  brand new in this release and still visibly in flux — that would only go
  stale again at the next patch. Instead it checks for OpenClaw's own
  "Running on an unsupported Node" warning, which the exempted path still
  writes to stderr even while exiting 0. That string is emitted by an
  exported, intentionally user-facing function
  (`formatUnsupportedNodeDiagnosticWarning`), which is more stable to key on
  than the logic that triggers it, but is still wording rather than a
  contract — if it goes silent in a future release, that is exactly the kind
  of drift this repo's checks exist to catch, and the next verification pass
  will find it.

- **A real regression in the v1.4.5 code, caught before it saw more traffic.**
  Rewriting the check to inspect combined stdout+stderr introduced a
  `grep -m1 '^OpenClaw '` with no match on truly empty output (a completely
  broken install, `--version` producing nothing at all). Under `pipefail`,
  grep's own no-match exit status propagated to the enclosing assignment, and
  `set -e` aborted the provisioning script right there — silently, with no
  `.fail` file written and no message at all, worse than the plain failure
  v1.4.5 was written to replace. Caught specifically by testing the "produces
  nothing" case, which the happy-path and exemption-bypass tests alone did not
  exercise. Fixed with an explicit `|| true` on that pipeline.

### Verified on 2026.9.4

- `engines.node` unchanged from 2026.9.3 (`>=24.16.0 <25 || >=26.1.0`) — no
  further tightening this release.
- All CLI surface used elsewhere in this script and README unchanged:
  `--install-daemon`, `--gateway-token`, `--skip-ui`, `--tui`,
  `gateway auth-token --show`, `gateway status --require-rpc`,
  `dashboard --no-open`, `doctor --lint`.
- `--gateway-token` still honored end to end (live non-interactive onboard,
  token stored verbatim, `mode: token`, `bind: loopback`).
- Control UI secure-context requirement and `openclaw-gateway.service` unit
  name both unchanged.

### Notes

- All three post-install cases were re-verified against the fixed script:
  a healthy Node (real version reported, no failure), the isolated unsupported
  Node 22 (now correctly fails with a diagnostic), and a completely broken
  install producing no output (now correctly fails instead of aborting
  silently).

## [1.4.5] - 2026-09-10

Routine drift check, five days after v1.4.4, on whatever `openclaw@latest`
resolves to today. Found that OpenClaw tightened its own Node requirement
inside a **patch** release with no announcement: 2026.9.2's `engines.node` was
`>=22.22.3 <23 || >=24.15.0 <25 || >=25.9.0`; 2026.9.3's is
`>=24.16.0 <25 || >=26.1.0`. Node 22 and Node 25 went from supported to
unsupported at any patch level, and the Node 24/26 floors both moved up.

### Fixed

- **A Node/OpenClaw incompatibility could install "successfully" and report
  provisioning OK.** `npm install -g` does not enforce the `engines` field by
  default (`engine-strict` is off), so `npm install -g openclaw@latest`
  succeeds even on a Node version OpenClaw's own runtime guard then refuses to
  run on — verified by installing 2026.9.3 and confirming `engine-strict` is
  `false`. The script's post-install check already fell back to
  `openclaw=unknown` when `openclaw --version` failed, but nothing treated
  `unknown` as a failure: provisioning still reported `OK
  (node=... openclaw=unknown)`, and the operator would only discover OpenClaw
  was unusable when `openclaw onboard` failed in step 2, disconnected from any
  hint about Node. `unknown` is now a hard failure — it prints OpenClaw's own
  diagnostic to the provision log and calls `fail()` with a message pointing at
  the Node/OpenClaw version mismatch and both ways out (`--node`,
  `--openclaw-version`). Verified with a stub binary reproducing the exact
  failure mode (install succeeds, `--version` exits non-zero to stderr) and
  confirmed the existing success path is untouched.

### Verified unaffected

- **The script's default path.** `--node` defaults to 26 via NodeSource, which
  always installs the newest patch of a major; current release is 26.8.2,
  comfortably above the new 26.1.0 floor. `--node 24` is likewise unaffected —
  NodeSource's current 24.x is 24.21.0, above the new 24.16.0 floor. Only
  `--node 22` and `--node 25`, at any patch, are now incompatible with
  `--openclaw-version latest` — and only with `latest`; both remain valid
  choices when pinning an older `--openclaw-version` that still supports them,
  which is why `SUPPORTED_NODE_MAJORS` was not changed.

### Notes

- Deliberately did not hardcode 2026.9.3's new floor into the script's
  pre-install Node gate (`22.22.3+/24.15+/25.9+`, still accurate for older
  pins). That gate is now documented as a baseline sanity floor, not the
  authoritative check — the authoritative one is the post-install
  `openclaw --version` probe added here, which reads OpenClaw's own live
  runtime guard for whichever version was actually installed, rather than a
  copy of a number that just proved it can go stale inside a single patch
  release.

## [1.4.4] - 2026-09-05

The instructions assumed SSH was the only way in. It isn't, and for many first
runs it isn't even available.

### Fixed

- **The Proxmox console was never mentioned as a login route.** The script
  installs only the *Proxmox node's* SSH key, and Ubuntu cloud images ship with
  `PasswordAuthentication no` (this script doesn't enable it), so SSH from any
  other machine fails `Permission denied (publickey)` with no password fallback
  — observed on a real run. The console needs no key, works from anywhere, and
  accepts the random console password the summary already prints. It is now
  offered alongside SSH in step 1 and in README step 1, with the key-only
  constraint stated plainly.
- **Step 4 was ambiguous about where the tunnel runs**, which breaks entirely
  for a console user. "Tunnel it from the machine whose browser you'll use" now
  reads "Run the tunnel ON THE MACHINE WHOSE BROWSER YOU WILL USE — not here,
  and not in the Proxmox console", and the step now shows how to append a
  public key to `~/.ssh/authorized_keys` from the VM, since a console-only
  operator has no working tunnel until they do.
- **Header said "finish it over SSH"**, contradicting the console route; now
  "finish it on the VM".
- The `Permission denied (publickey)` troubleshooting entry now leads with the
  console as a fix, rather than assuming access to the Proxmox node's shell.

### Notes

Steps 2 and 3 are genuinely identical on either route — both run entirely on
the VM. Only step 4 differs, because the tunnel is the one command that must
run somewhere else.

## [1.4.3] - 2026-09-05

Copy review of everything the script prints, including the conditional paths no
run had exercised. Text only — no behavior change beyond accepting `0` at the
storage prompt.

### Fixed

- **Storage picker column was ragged.** Sizes were left-aligned against a
  padded name, so `5493G` and `79G` did not line up. Right-aligned now — this
  is the one screen where the operator compares numbers to make a choice.
- **The picker listed `0) keep ...` but the prompt said "Choose 1-N".** `0`
  worked only by falling through the catch-all. It is now accepted explicitly
  and the prompt reads `Choose 0-N`, so the menu no longer advertises an option
  it does not name. Re-verified that `0`, blank, out-of-range, non-numeric and
  EOF all still keep the original storage.
- **Ambiguous override hint.** After auto-switching away from a full storage,
  "Pass --storage <original> to override this" could be read as overriding the
  *new* choice. Now: "To force the original despite the space warning, re-run
  with --storage <original>".
- **Failure paths asserted too much.** Both the FAILED and UNCONFIRMED variants
  printed "Node and OpenClaw are installed" — untrue when the install failed —
  followed by four confident steps. The failure branch now says provisioning
  was not confirmed, notes that cloud-init may still be finishing on a slow
  node, adds the `.fail` log to the diagnostics, and states plainly that the
  steps apply only once provisioning has actually succeeded, with the command
  to confirm it.
- **`FAILED (node=v26.8.1 openclaw=unknown)` read like a contradiction.** Now
  `FAILED (got as far as: ...)`, which is what the partial versions mean.
- **Advisories were front-loaded with explanation.** The storage advisory ran
  seven `[WARN]` lines before the actionable one; the remedy now appears on
  line three. The memory and staging advisories were tightened the same way.
- **Stale cross-reference.** The storage advisory told operators to "pick
  another storage with --storage <id>" — written before v1.4.0 made the script
  offer that choice itself.
- **"so no API key ever touches this host's logs"** became "no credentials",
  since v1.4.2 documents subscription sign-in as an alternative to API keys.
- Removed a duplicate blank line between the header and step 1.

## [1.4.2] - 2026-09-05

Re-verified the post-provision instructions against **2026.9.2** — the version
the hardware run actually installed, one release newer than the 2026.9.1 all
prior claims were tested on. Everything the script prints still holds; two
wording problems surfaced.

### Verified on 2026.9.2

- `--install-daemon`, `--gateway-token`, `--skip-ui`, `--tui` all still exist.
- `--gateway-token` is still honored: a live non-interactive onboard stored the
  passed token verbatim, with `mode: token` and `bind: loopback`.
- `gateway auth-token --show`, `gateway status --require-rpc`, and
  `dashboard --no-open` all still exist with the documented behavior.
- The systemd unit is still `openclaw-gateway.service`.
- The Control UI secure-context requirement — step 4's entire justification —
  is still in the dist bundle.

### Fixed

- **"The wizard will ask for your LLM API key" was misleading.** A
  pay-as-you-go API key is not required: OpenClaw supports OAuth/device-code
  sign-in against an existing subscription (ChatGPT, GitHub Copilot, Qwen,
  MiniMax, xAI and others). This is not a fallback but the preferred path for
  some models — upstream states `gpt-5.3-codex-spark` "is available only
  through ChatGPT/Codex OAuth ... OpenAI API-key auth cannot use this model."
  Both the printed instructions and README step 2 now say so, and README
  documents `openclaw models auth login --provider openai` for signing in
  after the fact.
- Step 2's token note said "OpenClaw 2026.9.1 applies the flag correctly",
  which read as version-specific; now `2026.9.1+`, with both releases named in
  the README.

## [1.4.1] - 2026-09-05

A clean v1.4.0 run on real hardware (PVE 7, same node as the v1.3.0 failure)
provisioned Node v26.8.1 and OpenClaw 2026.9.2 end to end and exited 0. Disk
import and resize on thin-LVM, snippet storage on a *different* storage than
the VM disk, cloud-init, DHCP IP detection, and QGA-confirmed provisioning all
worked. This entry records that, and fixes the one cosmetic flaw the run
exposed.

### Fixed

- **Doubled product name in the status line.** `openclaw --version` prints
  `OpenClaw <ver> (<hash>)`, and that whole string was stored verbatim, so the
  summary rendered `Provisioning : OK (node=v26.8.1 openclaw=OpenClaw 2026.9.2
  (3928bad))` — "openclaw=OpenClaw", with the hash's parentheses nested inside
  the host's own. The leading product name is now stripped, giving
  `openclaw=2026.9.2 (3928bad)`. The strip is a no-op if upstream changes the
  format, so an unexpected string still passes through intact rather than being
  mangled or blanked.

### Changed

- Status and Known Limitations now record the v1.4.0 hardware run, replacing
  the "not re-run on hardware" caveat that had been accurate until this run.

### Still unverified on hardware

- **The interactive storage picker** added in v1.4.0 never fired: the node had
  enough free space by then, so auto-selection took the quiet path. Its input
  handling is unit-tested but the prompt has not been seen on a real terminal.
- **The free-space advisory** also did not fire, which does not prove it works.
  `pvesm status` column units are assumed to be KiB; if they are actually bytes,
  the check computes a figure ~1024x too large and would silently never warn.
  Silence is consistent with both "storage has room" and "check is inert", and
  this run cannot distinguish them.
- **Onboarding** has not been repeated since July 2026, against a much older
  OpenClaw.

## [1.4.0] - 2026-09-05

Storage selection was capacity-blind: it preferred `local-lvm` whenever that
was active, with no regard for whether anything would fit. That is exactly how
the v1.3.0 hardware run failed — a full thin pool is still "active", so it was
chosen while a 5.7 TB storage on the same node sat unused. v1.3.1 added a
warning; this makes the *selection* itself account for space.

### Added

- **`--snippet-storage <id>`.** `SNIPPET_STORAGE_ID="auto"` had been declared
  alongside `STORAGE_ID="auto"` since the initial commit, but unlike its
  neighbor it was never wired to a flag — snippet storage could not be
  overridden at all. Explicit values go through the same snippets-content
  validation as auto-selected ones, and are now logged the way `--storage` is.
- **Capacity-aware auto-selection, with a prompt when someone is there to
  answer.** When the auto-selected storage has less than ~10 G free and another
  active storage has room:
  - **On a TTY**, it lists the storages with room and asks. Enter keeps the
    original; so does any unrecognized input, so a stray keystroke cannot
    relocate a VM. Verified against valid picks, `0`, empty, out-of-range,
    non-numeric, negative, and EOF.
  - **Non-interactively**, it switches to the roomiest storage that fits and
    warns loudly, naming the flag to override. Chosen over failing fast because
    thin pools are overprovisioned and "looks full" is not reliably fatal, and
    over silence because relocating VM data deserves a record.
  - **An explicit `--storage` is never overridden** — only warned about if it
    looks tight. Auto-detection may guess; an operator's stated choice is not
    second-guessed.

  Prompting works with the documented one-liner because `bash -c "$(curl ...)"`
  passes the script as an argument, leaving stdin free — verified. The usual
  `curl | bash` makes the script itself stdin, which is why prompting is
  impossible there and why this stays conditional on `[ -t 0 ]`.

### Notes

- This is the script's first interactive prompt. Every non-interactive path —
  cron, CI, piped runs, and any run with `--storage` — behaves exactly as
  before apart from clearer warnings, so unattended use is unaffected.
- The menu's list loop reads from a here-string rather than stdin, so it does
  not consume the answer intended for the prompt.

## [1.3.2] - 2026-09-05

Follow-up to the v1.3.1 hardware findings. Asked whether the missing free-space
check had been *removed* at some point, so the history was audited: it had not.
It never existed in this script (9 commits, no removals), and it is absent from
`proxmox-bun-vm` too, so it was not inherited and dropped in the derivation —
it was a gap, not a regression. Comparing the two scripts' full check
inventories, this one has 83 guards to the parent's 50, and every parent check
has an equal-or-stronger equivalent here.

That reframed the question usefully: rather than hunting for removed checks,
audit for *other gaps of the same class* — failures that happen expensively
late but are cheaply detectable up front. Two more turned up.

### Added

- **Host memory advisory.** The script already warned when `--cores` exceeded
  the node's CPU threads, but never compared `--memory` against available host
  RAM — an asymmetry, and the more damaging of the two, since memory the node
  does not have makes `qm start` fail outright or pushes it into swap. Reads
  `MemAvailable` from `/proc/meminfo`; warn-only, matching the cores precedent,
  because overcommit and ballooning are legitimate on a homelab node.
- **Image staging space advisory.** The cloud image is downloaded to `/tmp` on
  the node before import. On a typical Proxmox install `/` is a modest LV while
  `local-lvm` takes the rest, so a ~700 MB image can fill it — and the existing
  guard reports `Download failed: <url>`, which reads as a network problem and
  sends you debugging the wrong thing. Warns when the staging filesystem has
  under 2 G, via POSIX `df -Pk`.

### Changed

- **The image staging directory now honors `TMPDIR`** (`mktemp
  "${TMPDIR:-/tmp}/..."`, previously a hardcoded `/tmp`). This exists so the
  advisory above can offer a real remedy rather than just naming the problem;
  default behavior is unchanged.

Both advisories are fail-soft: an unreadable `/proc/meminfo` or unparseable
`df` output skips the check rather than blocking a run. Verified on real Linux
(values parse correctly) and against forced low/healthy/unreadable inputs.

## [1.3.1] - 2026-09-05

Findings from the first v1.3.0 run on real hardware (PVE 7, pve2). The run
failed at disk import because the node's `local-lvm` thin pool was out of data
space — an environmental problem, not a script defect. Everything up to that
point worked, including v1.3.0's new code, and cleanup destroyed the VM and
removed the downloaded image correctly. But the failure exposed two real gaps.

### Fixed

- **The script emitted an undocumented exit code.** `qm importdisk` was
  unguarded, so under `set -e` its own status propagated — the failed run
  exited `5`, while the README documents `0`/`1`/`2`. Seven other `qm` calls
  could leak a status the same way. The cleanup trap now normalizes any
  unexpected status to `1`, or `2` when the VM was deliberately kept, while
  preserving the deliberate signal codes `130`/`143`. Verified across raw
  statuses 0/1/2/5/77/130/143, and SIGINT/SIGTERM behavior confirmed unchanged
  from before the edit.
- **`qm importdisk` is now guarded** with an error that names the likely cause
  rather than leaving the operator with a raw LVM message: it points at
  `pvesm status --content images` and `lvs -o ...,data_percent,metadata_percent`
  and suggests `--storage <id>`.

### Added

- **Free-space advisory before the download.** The script already checked that
  the target storage is active and images-capable, with a comment explaining
  that the point was to avoid failing "at qm importdisk, AFTER the download and
  VM creation" — but it never checked free space, which is exactly how the run
  above burned a ~600 MB download plus a VM create/destroy cycle before
  failing. It now reads the `Available` column (already documented in a comment
  at the top of that section, previously unused) and warns when the storage
  reports under ~10 G, adding an `lvs` hint under 4 G.

  Deliberately **warn-only, and fail-soft**: thin pools are overprovisioned by
  design, so a low "available" figure is not reliably fatal, and an unparseable
  row skips the advisory rather than blocking a run that would have worked.
  Same posture as `get_latest_lts()`. Verified against realistic `pvesm status`
  output for a full pool, a healthy pool, an inactive row, and a missing
  storage.
- Troubleshooting entry for `Cannot create new thin volume` /
  `thin pool ... reached threshold`, including the metadata-exhaustion variant
  that fails the same way while data space still looks fine.
- Exit-code table now documents `130`/`143` and states the normalization
  guarantee. Requirements table now lists the ~10 G free-space expectation.

### Notes

- Ubuntu LTS auto-detection resolved to `resolute` and its cloud image
  downloaded and verified normally, so the pre-release-codename risk documented
  under Known Limitations did not materialize on this run.
- The KiB unit assumption for `pvesm status` columns could not be verified
  without a Proxmox host. Because the check is warn-only, a wrong assumption
  would produce a spurious warning rather than a blocked run; the next hardware
  run will confirm it.

## [1.3.0] - 2026-09-05

Compatibility pass against OpenClaw 2026.9.1 (this repo was built against
2026.7.1-2). The provisioning path needed nothing: Node version requirements,
NodeSource majors, the apt package list, and the `cmake` native-module
rationale were all reconfirmed against a live 2026.9.1 install. The defect was
somewhere nobody had re-read — the instructions the script prints *after*
provisioning.

**Not re-run on Proxmox hardware.** Verified against a live OpenClaw 2026.9.1
install, by rendering the summary block with stub values, and by host-side dry
runs of argument parsing and the guest script's argument plumbing. The last
hardware run was v1.1.0 in July 2026.

### Fixed

- **The script's closing instructions contradicted its own README, and led
  operators into a guaranteed failure.** They told you to pass
  `--gateway-bind lan` and then open `http://<vm-ip>:18789` — the one URL that
  can *never* authenticate a browser, because the Control UI mints a WebCrypto
  device identity that only exists in a secure context (HTTPS or localhost).
  The README was rewritten around this in v1.2.0 and given four working access
  paths; the script's own output was never brought in line. It now drops
  `--gateway-bind`, keeps the gateway on its loopback default, and prints a
  real step 4 with the SSH-tunnel command inline. The stale "you chose a LAN
  bind" security note — the operator never chose anything, there is no bind
  flag — is replaced with an accurate loopback + token-auth one.
- **The `--gateway-bind`/`--gateway-token` onboarding bug is resolved
  upstream.** Confirmed broken live in 2026.7.1-2 (silently ignored by the
  default onboarding flow); re-tested against 2026.9.1 (non-interactive run,
  both flags, root and non-root) and both now land correctly in
  `openclaw.json`. README step 2 and the step 3 token check are reworded from
  an unconditional "this is always broken" claim to version-aware framing. The
  sync command stays, because it is harmless and idempotent either way — and
  because `--openclaw-version` now lets you pin a release that still has the
  bug.
- **Resource-sizing figures were stale and misordered.** OpenClaw's installed
  package roughly doubled since 2026.7.1-2 (measured: 520 M alone on 2026.9.1,
  against a 778 M *combined* Node+OpenClaw figure from 2026.7.1-2). Each row
  now names the version it was measured against, and the rows are ordered so
  the cross-reference between them reads correctly.
- Corrected a comment claiming an "8-package install" (it is 10) and a stale
  footprint comment citing OpenClaw at 83.4 MiB.

### Added

- **`--openclaw-version <ver>`** — pin OpenClaw to an npm version or dist-tag
  for reproducible builds. Defaults to `latest`, so existing behavior is
  unchanged. Threaded to the guest as a third positional argument to the
  provisioning script, since that script lives in a *quoted* heredoc where host
  variables cannot expand. Validated by an anchored regex whose leading
  alphanumeric requirement is the injection barrier — it rejects `-`/`--` (npm
  flag injection) and `@`/`/` (package-spec substitution such as
  `github:owner/repo`) before the value ever reaches the runcmd YAML. The
  requested version is echoed in the startup banner and the summary.
- Adopted OpenClaw 2026.9.1 commands that supersede hand-rolled workarounds,
  all verified live: `gateway auth-token --show` (read the live token instead
  of blind-setting it), `gateway status --require-rpc` (exits non-zero when the
  probe fails, so it works in a `&&` chain), `dashboard --no-open` (prints the
  Control UI URL with the token rather than hand-assembling a `#token=`
  fragment), `gateway probe --ssh` (separates "tunnel broken" from "token
  wrong"), `doctor --lint` (a new Troubleshooting entry, with `--json` and
  `--fix`), and `gateway diagnostics export`.
- Onboarding's `--skip-ui` flag documented as the supported way past the
  first-chat step, replacing the previous "press Ctrl+C" advice.

### Changed

- **Removed the two onboarding screenshots.** They were captured on 2026.7.1-2
  and could not be re-verified: the 2026.9.1 re-check ran `--non-interactive`
  with every prompt skipped, which bypasses that sequence entirely, and the
  release added `--tui`/`--classic`/`--modern`/`--skip-ui`, implying the wizard
  changed. Step 2 now describes the flow's shape in text and says plainly that
  wording varies by release. The Control UI failure screenshot is **kept** —
  that failure mode was re-confirmed present in 2026.9.1.

### Verified unchanged against 2026.9.1

- The Control UI secure-context requirement — the string `control ui requires
  device identity (use HTTPS or localhost secure context)` and cause
  `control-ui-insecure-auth` are both still in the dist bundle. Options A–D
  remain necessary.
- The non-root gateway log path (`/tmp/openclaw-<uid>/openclaw-<date>.log`)
  used in Troubleshooting. A root-only variant without the uid suffix briefly
  looked like a regression; it does not apply to the non-root user this script
  creates.
- `koffi`, a new native dependency, ships the same
  per-platform-prebuild-with-source-fallback pattern as `@lydell/node-pty` and
  `sqlite-vec` — the `cmake` this script already installs covers the fallback,
  so the package list is unchanged.

### Deliberately not done

- Running `openclaw doctor --lint` during provisioning. Tested and rejected: at
  that point onboarding has not run, so doctor reports `Gateway auth is off or
  missing a token`, `gateway.mode is unset`, and `Gateway is only bound to
  loopback` — all three being exactly the state this script intends to leave
  behind. Wiring that into the summary would cry wolf on every successful run.
  Doctor is documented in Troubleshooting instead, where it runs after
  onboarding and its findings mean something.

## [1.2.1] - 2026-07-29

### Added

- **Option D — nginx + self-signed TLS** as a fourth Control UI access path
  in the README, alongside the SSH tunnel, Tailscale Serve, and Cloudflare
  Tunnel options from 1.2.0. Adopted after a comparative review of four
  other Proxmox+OpenClaw installer projects; one of them solves the Control
  UI's secure-context requirement by terminating a self-signed cert with
  nginx in front of the loopback-bound gateway, giving a permanent
  `https://<vm-ip>/` with no client-side tunnel to maintain. Applied our
  own hardening standard rather than copying it as-is: the reference
  implementation never `chmod`s the generated TLS private key (relies on
  default umask); ours sets `600` explicitly, and carries the same
  "this script doesn't firewall it for you" caution already given for
  `bind=lan`, since a LAN-wide HTTPS port is the same exposure class.

## [1.2.0] - 2026-07-29

`openclaw-vm.sh` itself is unchanged since this release shipped — every entry
below comes from actually running the script and completing OpenClaw
onboarding end to end on real Proxmox hardware (PVE 7, `local-lvm` + a
directory snippet storage), plus a 19-agent adversarial re-review of the code.

### Fixed

- **Critical: signal-trap resume bug.** `trap cleanup EXIT INT TERM` never
  called `exit`, so in bash the handler ran and the script *resumed*.
  Ctrl-C during the wait loop destroyed the VM, then the script silently
  kept polling the now-destroyed VM to completion and exited 2 — the code
  documented to mean "VM kept for inspection" — for a VM it had just
  destroyed. Fixed with the canonical split-trap form
  (`trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM`);
  verified live under a real SIGINT (old pattern completes all loop
  iterations and exits 0; new pattern stops immediately and exits 130).
- **`--gateway-bind` silently ignored during onboarding.** The default
  guided `openclaw onboard` flow only honors `--gateway-bind` under
  `--flow quickstart`/`--flow manual`. Every gateway installed via this
  script's documented command came up `bind=loopback` regardless of what
  was passed — confirmed live, and `gateway install` (what
  `--install-daemon` runs) has no `--bind` flag at all.
- **`--gateway-token` silently ignored during onboarding**, same failure
  class. Onboarding minted its own random token that didn't match the
  pre-generated `~/.openclaw/gateway-token` file, and `config get` redacts
  secrets so there was no way to read the real one back. Step 3 now makes
  the file token authoritative via `openclaw config set gateway.auth.token`.
- **Leading zeros parsed as octal.** `--memory 010000` passed the 2048 MB
  floor as octal `4096` while `qm` would allocate decimal `10000`;
  `--swap 0G` passed validation, skipped the disable branch (exact string
  match on bare `"0"`), and silently produced no swapfile while claiming
  one. All numeric flags now reject leading zeros.
- **YAML boolean/null injection via `--user`.** Usernames like `no`, `off`,
  `null` pass the Linux-username regex but YAML 1.1 loads them as
  booleans/`None` when unquoted in the generated user-data, silently
  attaching the account and SSH keys to a non-string. Reproduced with
  PyYAML; fixed by quoting the `name`/`password` scalars.
- **User/group assumption.** `install -o "$VM_USER" -g "$VM_USER"` assumed
  the primary group matches the username; `no_user_group` or a pre-existing
  account breaks that and aborted provisioning with
  `install: invalid group: '<user>'`. Now resolved via `id -gn`.
- **Gateway token file briefly world-readable.** A bare redirect created it
  `0644 root:root` under root's umask before the ownership/mode fix landed.
  Now created with its final mode via `install -m 600` before any content
  is written, with an assertion that fails loudly if it's ever wrong.
- **Cloud-init snippet and host log both created `0644`.** Both contain the
  console password in plaintext; the snippet can't be deleted after
  provisioning since PVE re-reads it every boot, so it stayed
  world-readable on the Proxmox node indefinitely. Both are now `0600`.
- **`cmake` and `python3` missing from the package list.** OpenClaw's own
  installer installs these unconditionally as a native-module build
  fallback; without them, a missing prebuilt binary for the guest's exact
  Node ABI/arch was an unrecoverable provisioning failure.
- **`--disk`/`--memory` floors were meaningless.** `--memory 1` and
  `--disk 512M` (the help text's own example) both passed validation and
  failed expensively later — after image download and VM creation. Real
  floors added: memory ≥ 2048 MB (recommend ≥ 4096), disk ≥ 8G (recommend
  ≥ 20G), sized from a measured install footprint (apt ≈645 MB, Node +
  OpenClaw ≈778 MB).
- **`KEEP_VM` set too late.** Only set immediately before the final exit,
  so a signal during the ~60s post-failure IP-detection grace window (or
  even after a full success) could destroy the VM the summary was about
  to report on. Now set the moment the outcome is known.
- **Storage fallback and `--storage` override both under-validated.** The
  fallback didn't filter by `--content images` (picks an unusable `dir`
  storage on ZFS-root nodes); a user-supplied `--storage` was checked only
  against static `storage.cfg`, not live `pvesm status`, so a disabled or
  other-node storage passed and failed at `qm importdisk` after the VM
  already existed.
- **`qm destroy` failure reported as success.** The cleanup trap printed
  "Destroyed VM" unconditionally even when `qm destroy` actually failed
  (e.g. a locked config from a killed mid-`importdisk` run).
- Guest-controlled text (QGA status output, guest-reported IP) is now
  sanitized before reaching the host terminal/log — a compromised guest
  package could otherwise inject terminal escapes or a malformed IP into
  the printed copy-paste SSH command.

### Added

- Swap support (`--swap`, default `2G`) — Ubuntu cloud images ship with
  none, making any memory spike an instant OOM-kill during the apt/npm
  install phases rather than a slowdown.
- `--storage <id>` flag to override disk-storage auto-detection.
- Screenshots of the three points in setup that actually surprised a real
  operator: the onboarding security disclaimer, the unexpected first-chat
  "name your agent" session, and the Control UI's misleading
  "Could not connect" error.
- Full lettered walkthrough of every `openclaw onboard` prompt (security
  disclaimer → LLM provider auth → messaging channel → web search
  provider → first-chat session), including both options — answer the
  agent's naming prompt, or Ctrl+C past it — for the optional final step.
- Line-by-line explanation of every command in step 3 (why
  `XDG_RUNTIME_DIR` is needed, what `enable --now` actually does, why
  `gateway status` matters) instead of one throwaway sentence.
- Three documented, verified Control UI access paths — SSH tunnel,
  Tailscale Serve, Cloudflare Tunnel — replacing guidance that turned out
  to be impossible: the Control UI requires a secure context (HTTPS or
  localhost) for its browser-side device identity, so
  `http://<vm-ip>:18789` can never work in a browser regardless of bind
  mode or token correctness.
- Troubleshooting entries for: SSH `Permission denied (publickey)` from
  the wrong machine, the Control UI secure-context error (with the raw
  gateway-log technique used to diagnose it), `sudo` failing under an
  expired initial password despite `NOPASSWD`, and permission
  verification commands.
- Mock-PVE test harness (stubbed `qm`/`pvesh`/`pvesm`/`qemu-img`) exercising
  the happy path and the create/resize/provision failure paths with their
  expected exit codes and destroy behavior.

### Changed

- `bind=lan` is now documented as being for native non-browser clients and
  external reverse proxies only — not for direct browser access to the
  Control UI, which needs a secure context instead.
- Resource-sizing guidance in the README replaced with measured figures
  (645 MB apt, 778 MB Node+OpenClaw) rather than estimates.

### Security

- Documented that the SSH key auto-detected and embedded is the **Proxmox
  node's** key, not the operator's own workstation — connecting from a
  different machine fails at the SSH handshake before any password prompt.
- Documented token rotation (`openssl rand -hex 32` → `gateway.auth.token`
  → `gateway restart`) for any token that may have been exposed (screen
  share, chat log, etc).

## [1.1.0] - 2026-07-29

Initial public release.

### Added

- `openclaw-vm.sh`: creates an Ubuntu cloud-image VM on Proxmox VE via
  `qm`/cloud-init, installs Node.js (NodeSource, version-gated against
  OpenClaw's documented minimums) and OpenClaw (`npm install -g`), enables
  systemd lingering so the gateway survives logout/reboot, and
  pre-generates a gateway auth token — all without ever running
  `openclaw onboard`, so no LLM API key touches this script or the
  Proxmox host log.
- Auto-detection of disk storage (preferring `local-lvm`, filtered by
  `images` content), snippet-capable storage, network bridge, and SSH key.
- Status polling via the QEMU Guest Agent rather than SSH — cloud-init's
  `chpasswd: expire: true` makes PAM reject every non-interactive SSH
  command for the new user until the password is changed interactively,
  so SSH-based polling could never have worked here.
- Cleanup trap: destroys the VM on failure before it's provisioned, and
  keeps it (via a `KEEP_VM` flag and exit code `2`) when provisioning
  itself fails, so there's something left to inspect.
- One-liner install via `curl | bash`, mirroring the parent
  [proxmox-bun-vm](https://github.com/wesley83/proxmox-bun-vm) project's
  install pattern.

Scaffolding (storage/snippet detection, cleanup trap, tee logging) is
derived from `proxmox-bun-vm`, adapted with several defect fixes documented
in the initial commit.

[1.7.1]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.7.0...v1.7.1
[1.7.0]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.6.0...v1.7.0
[1.6.0]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.5.0...v1.6.0
[1.5.0]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.4.6...v1.5.0
[1.4.6]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.4.5...v1.4.6
[1.4.5]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.4.4...v1.4.5
[1.4.4]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.4.3...v1.4.4
[1.4.3]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.4.2...v1.4.3
[1.4.2]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.4.1...v1.4.2
[1.4.1]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.4.0...v1.4.1
[1.4.0]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.3.2...v1.4.0
[1.3.2]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.3.1...v1.3.2
[1.3.1]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.2.1...v1.3.0
[1.2.1]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/wesley83/proxmox-openclaw-vm/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/wesley83/proxmox-openclaw-vm/releases/tag/v1.1.0
