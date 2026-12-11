# cmux Mac mini runner runsheet

Turns one cmux Mac mini into a persistent GitHub Actions self-hosted runner for
`manaflow-ai/cmux`, labelled `self-hosted,macOS,ARM64,glaeda-mini`. The tool is
`scripts/glaeda-cmux-runner`, also reachable as `scripts/glaeda-mini-setup --runner`.
Plan is the default and changes nothing; `--apply` acts; `--uninstall --apply` undoes it.

Registering a runner does not move any job. Jobs move only when a repository
variable points at the `glaeda-mini` label (step 4), and deleting that variable moves
them back to Blacksmith.

## 1. Prerequisites (operator, on the mini)

- Apple silicon Mac mini, logged in as the build user, with the Command Line Tools
  (`xcode-select --install`) and Homebrew.
- `scripts/glaeda-mini-setup --apply` already run, so `glaeda-disk` is on
  `~/.local/bin` (optional: without it the hooks skip disk pressure).
- Either `gh` on the mini, logged in as a `manaflow-ai/cmux` admin (runner
  registration needs admin): `brew install gh && gh auth login`. Or no `gh` on the
  mini at all, with the token minted on the operator's machine (section 2b). The
  second keeps admin credentials off a shared build host.
- A glaeda checkout: `git clone https://github.com/teamleaderleo/glaeda ~/Projects/glaeda`.
- The cmux Xcode pin and `pmset` settings from `glaeda-mini-setup` operator steps, so
  jobs can build once routed. cmux jobs select Xcode by path from repository
  variables (`CMUX_CI_XCODE_APP_PR`, `..._MACOS_15`, `..._MACOS_26`), not through
  `xcode-select`, so that exact path must exist as a real directory (not a symlink).
  Pass it as `--xcode-app /Applications/Xcode_26.6.app` and the plan warns when it
  is missing. `gh variable list --repo manaflow-ai/cmux | grep XCODE` shows the pins.
- Automatic login for the build user (`sysadminctl -autologin status`). The runner is
  a LaunchAgent in that user's GUI session, so it starts again after a reboot only
  when the user logs in automatically.
- A GUI-less EC2 Mac uses the system domain instead: pass `--headless` (the fleet
  command adds it automatically for manifest members with `gui: false`). The apply
  path installs a root-owned supervisor and a `UserName` LaunchDaemon, so listeners
  return after reboot without a GUI login. This requires passwordless sudo on the host.
- Keep maintenance in the same domain: run `scripts/glaeda-mini-setup --hygiene-only
  --headless --apply`. Without `--headless`, disk pressure, eviction, and OTA update
  agents are only `gui/$uid` LaunchAgents and do not run on a GUI-less EC2 Mac.

## 2. One command

Look at the plan first, then apply:

```bash
cd ~/Projects/glaeda
scripts/glaeda-mini-setup --runner            # plan, no side effects
scripts/glaeda-mini-setup --runner --apply    # install, register, start
```

Useful flags: `--name NAME` (default `<short hostname>-glaeda`), `--labels a,b` or `--manifest M --member NAME` (section 2c)
(extra labels), `--org ORG [--group GROUP]` instead of the default
`--repo manaflow-ai/cmux`, `--runner-dir DIR` (default `~/actions-runner-glaeda`),
`--runner-version V --runner-sha256 HEX` to pin, `--replace` to take over an existing
registration with the same name, `--headless` for an EC2 system LaunchDaemon, or
`--output json` for the receipt.

What `--apply` does:

1. Picks an official `actions/runner` `osx-arm64` release without spending the minis'
   shared unauthenticated API quota: `--runner-version`, else the version another
   instance on the mini already runs, else a tarball already in the mini's cache, else
   the latest the fleet operator read once per apply (`--latest-runner-version`), else
   one API read (gh, or `GH_TOKEN`/`GITHUB_TOKEN`), else the pinned fallback in the
   script. It verifies the tarball's SHA-256 (release notes and asset digest must agree,
   or the pin), keeps it in `~/Library/Caches/glaeda/actions-runner/<version>/` with a
   `release.json` marker so a mini downloads each version once, and unpacks it into
   `~/actions-runner-glaeda`.
2. Gets a one-time registration token with `gh api -X POST .../registration-token`
   and runs `config.sh --unattended` (persistent, not ephemeral, so `_work` keeps hot
   state). The token is read from gh's stdout into memory and passed to `config.sh`
   only as `ACTIONS_RUNNER_INPUT_TOKEN` in that child's environment, which the runner
   reads and clears. It is never in an argv, a file, a log, or the output.
   `config.sh` overwrites `.path` with the PATH it ran under (a bare one over ssh), so
   afterwards the entries of the old and new `.path` are merged and `/opt/homebrew/bin`,
   `/usr/local/bin` and the user's `~/.cargo/bin` are made sure of (`keep_runner_path`).
   The LaunchAgent sets its own PATH; `.path` is what `bin/runsvc.sh` would run under.
3. Writes the job hooks into `~/actions-runner-glaeda/glaeda-hooks/`:
   - job-started admits only `push`, `pull_request`, `merge_group`,
     `workflow_dispatch`, `schedule` and `workflow_run` (so `issue_comment`,
     `check_run` and the like, which can act for a fork PR with secrets, are refused).
     It refuses the job (exits 1 before any step runs) for
     `pull_request_target`, for any pull request whose head repository is a fork, is
     missing, or differs from the base repository, for a `workflow_run` from another
     repository, for any repository other than `manaflow-ai/cmux` (at org scope: outside the org, 2e2), and whenever the
     event payload is missing or unreadable. Admitted jobs then run
     `glaeda-disk --pressure --apply --top 0` with a 120 s timeout that never fails
     the job.
   - For an HQ checkout, the admitted job gets a job-local Git wrapper through `GITHUB_PATH`.
     During `actions/checkout`, before a fetch or checkout from the HQ HTTPS origin configured for the fleet loopback proxy,
     it tests the tunnel with a CONNECT bounded at five seconds. A transport failure before any
     CONNECT response selects direct HTTPS for that command, including lazy blob downloads.
     An HTTP denial preserves the proxy, as does an explicit per-remote proxy. The diagnostic
     `fleet proxy returned no CONNECT response` identifies this recovery in the checkout log.
     A checkout whose git carries the job's token (`actions/checkout`'s `http.<url>.extraheader`, in the
     repository's config or its included credentials file) skips the tunnel with no probe (`this checkout carries
     the job's token`): the tunnel is there for anonymous fetches, which GitHub blocked from the office address.
     The cmux wrapper does the same for its fetches and other commands (`this fetch carries the job's token`), but
     not for `git submodule update`, whose clones are other repositories with no token.
     The cmux mirror and its fetch counts stay scoped to cmux jobs. `GLAEDA_GIT_SHIM=0`
     disables the wrapper.
   - An admitted job is then held to the fleet host (`/Users/Shared/cmux-build-fleet`),
     so a PR job never lands on a mini that is busy with other work. It is refused, so
     cmux's rescue re-runs it on Blacksmith, when the host is reserved
     (`reservation.json`, `glaeda-reservation/v1` with integer Unix-second `since` and
     `until`, active while now is before `until`, whoever owns it; an unreadable or
     invalid marker also refuses, an expired one is ignored; parsed by
     `glaeda_reservation.py`, which the installer puts next to the hook), when free disk is below `--min-free-gib` (from the manifest's
     `disk.min_free_gib` with `--manifest`; the gui and session runners, which take cmux-next
     tours, use at least cmux's `scripts/cmux-next/tour-requirements.json` floor, vendored in
     the hook and checked against cmux by `glaeda-cmux-tour-floor-check` in CI),
     or when another build holds `host.lock`, the
     `flock` that `with-host-lock` and the build worker take. Otherwise the job takes that
     lock: a small detached holder keeps it until job-completed releases it or the job's
     `Runner.Worker` exits, so fleet builds wait for the PR job and a crash cannot leave
     the lock held. A machine without `host.lock` skips the lock.
   - With `--manifest`, the hook also requires an eligible Glaeda node on its class
     toolchain (`--require-eligible --fleet-class <hardware> --toolchain-xcode <app>`,
     baked in from the member's `hardware` and first verified Xcode). It refuses with
     `refused: node not eligible (...)` unless the node status from the staged
     generation's `cmux_fleet.py status` (the command `glaeda-mini-enroll` uses) says
     `eligible` with `routingCandidateEligible` true and the build role eligible, the
     enrollment references `~/.config/glaeda/cmux-fleet/class-acceptance/<hardware>.json`
     (or this node is that receipt's source: its enrollment references no class receipt,
     and its node id, enrollment generation, Glaeda generation, toolchain generation,
     toolchain identity and semantic result all equal the receipt's),
     that receipt validates (its digest recomputed by the generation's
     `validate_class_acceptance`) and records all six toolchain strings, and `rustc`,
     `cargo`, `zig`, `xcodebuild` and `xcrun --show-sdk-version`, run from `$HOME` on the
     runner's own PATH (the job's PATH), print exactly those strings, all within one
     20 s budget. Other fleet jobs on the same mini (the cmux-ci dev-build worker) flip
     the global `rustup default`, so after taking the host lock the hook first sets it
     back to the receipt's toolchain, provided that toolchain is already installed.
     Under the lock no other fleet job runs, so the default holds for the whole job.
     `RUSTUP_TOOLCHAIN` is deliberately not used: it would override cmux's
     `rust-toolchain.toml` pins (DiffSidecar 1.88.0, cmux-tui 1.95.0, iroh-relay-minter
     1.91.0). The DiffSidecar pin itself is checked with `rustup run`. A refusal after
     the lock is taken releases it. The runner's PATH is exactly cmux's workload PATH
     (`/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`), so a tool under
     the user's home never shadows the accepted one. The default is only changed when
     `rustc --version` differs from the receipt, and `python3` on that PATH must be 3.13
     or newer (cmux's profile runner needs it). To see what a job would get without
     touching anything: `glaeda-cmux-runner-hook check --fleet-class <hardware>
     --toolchain-xcode <app>`, run with the workload PATH, is read-only (no lock, no
     rustup change). The check takes about a second and runs
     on every job, so a mini that drifts or loses eligibility stops taking PR jobs at
     once, and refusal recovery re-runs the job elsewhere.
   - Jobs build with the pool Xcode (`--toolchain-xcode`), never past it. On cmux21
     (macOS 27, 2026-10-21) Command Line Tools 27 made `xcrun --show-sdk-path` answer
     `/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk` (Swift 6.4) even with
     `xcode-select` and `DEVELOPER_DIR` on Xcode_26.6, and the gate, started through the
     `/usr/bin/python3` xcrun shim, passed the shim's `SDKROOT` to `Runner.Listener` and so
     to every job: cmux-next's fast tier failed "this SDK is not supported by the
     compiler", and once the CLT were moved aside the job-started hook itself could not
     start until the runners restarted. So:
     - `listen.sh` runs `unset SDKROOT TOOLCHAINS` and exports
       `DEVELOPER_DIR=<pool Xcode>/Contents/Developer`; the gate scrubs its own
       environment the same way and starts `run.sh` with it (`listener_env`). A listener a
       reloaded gate adopts from an older gate with another environment is stopped once
       idle and started clean. The hooks run under a python3 that is not the shim
       (`glaeda-cmux-runner` prefers PATH's python3, then Homebrew's; the shim last).
     - job-started refuses when the runner's environment still sets `TOOLCHAINS` or an
       `SDKROOT` outside the pool Xcode, and pins an admitted job's later steps to
       `DEVELOPER_DIR` through `$GITHUB_ENV` when the runner's environment does not.
     - With `--require-eligible`, job-started (and the gate's eligibility look, which then
       holds the listener off) runs `xcrun --show-sdk-path` and `xcrun swiftc --version` in
       that clean environment and refuses with `toolchain: xcrun resolves <path> outside
       Xcode_26.6; ...` when the SDK is not inside the Xcode's `MacOSX.platform`, when the
       Swift version differs from the Xcode's own `XcodeDefault.xctoolchain` swiftc, or when
       the SDK's `SDKSettings` major is newer than the Xcode's. It also refuses when `xcrun
       --find` fails for a tool cmux jobs use (swift, swiftc, clang, git, make, ld,
       xcodebuild, python3), or when `python3 -c 'import sys'` fails for PATH's python3 or
       the `/usr/bin/python3` shim: on cmux21, once the CLT were moved aside, a stale
       `SDKROOT` made the shim exit 72 ("xcode-select: Failed to locate 'python3'") and
       app-compile, fast-tier and web-bundles failed as infra. The probes run after the
       receipt probes (which keep their 20 s), as one shell batch in its own process group
       under its own 15 s deadline, killed whole at the deadline;
       a probe that did not finish, or printed nothing, is no answer and refuses nothing,
       so a loaded mini never leaves the fleet for it (the exact receipt check still
       compares `xcrun --show-sdk-version`). A pass that saw the SDK path and both Swift
       versions is cached for 10 minutes in
       `~/.local/state/glaeda/cmux-runner/xcode-probe.json`; a refusal or a partial answer
       never is. An `SDKROOT` that is an SDK name (`macosx`) is not a leak; only a path is.
     - glaeda-mini-health reports the same mismatch as `toolchain_mismatch` (error, root's
       fix: move `/Library/Developer/CommandLineTools` aside), so ci-dash alerts.
   - With weighted capacity (`--capacity-units N`, baked in from the manifest class for
     every member, see 2d), the job takes a share of the mini instead of the whole host
     lock. It holds a shared `flock` on `host.lock` (so `with-host-lock`'s `LOCK_EX`,
     the build worker, waits for every PR job, and a held worker lock refuses them),
     plus units and tokens under `/Users/Shared/cmux-build-fleet/capacity`, all as
     `flock`s held by the job's detached holder, so a crash frees them. Units are cores:
     `--capacity-units` is the mini's core count (14 on a std M4 Pro) and a job costs the
     cores it is measured to use, the p75 of its own CPU over the job, rounded up (the
     hook's `CLASS_COST` by class and `JOB_CORES` for a job far from its class, from a week
     of `glaeda-cmux-jobs.jsonl`; the numbers below are the class costs). The cost comes
     from `GITHUB_JOB`: `macos-compile-admission` 5 units plus the `persistent-dd`
     token (one writer of the kept DerivedData at a time), `tests-build-and-lag` 1 unit
     plus the `gui` token (one console session), `app-host-unit-tests` 1 unit (on a mini
     with more than one root it takes the `gui` token itself with take-gui in the step
     before its restore, so its product fetch leaves the console session to other GUI
     jobs; a one-root mini gives it the token at job start),
     test-e2e's `build` (compile, then the selected tests in the console session) 4 units
     (it takes the `gui` token itself before its tests, with take-gui), test-e2e's `test` 1
     unit plus the `gui` token, `cli-product-tests` 1 unit plus the `gui` token (its XCTest
     run shares the user's testmanagerd with the GUI jobs, see 2h2),
     `swift-package-tests` 4 units, the side lanes `cli-pipe-regressions` and the other light
     ids 2 and `remote-daemon-macos-tests` and `claude-wrapper` 1, an isolated job 4, and any
     other job counts as a compile. cmux's signing jobs (`SIGNING_JOBS`: the release-environment jobs that put the
     Developer ID key in a temporary keychain) take the `exclusive` class: every unit and both fast tokens, never
     given back early, waiting at most 300 s for the mini to drain before a refusal sends the re-run to Blacksmith.
     A nightly signing job on the nightly slot (cmux sends one to a busy mini's idle nightly slot when no mini is
     drained) waits up to `SIGNING_DRAIN_WAIT_S` (3600 s) instead: as a nightly waiter it stops every other admission
     and holds every other runner's gate on the mini, so the running jobs finish and nothing new starts; then it takes
     the whole mini, or is refused and the run's Blacksmith job signs. The bound outlasts a whole running job (a
     cmux-next swift-test runs 30 to 40 min), not just a compile: at 600 s every capacity refusal on cmux12s and
     cmux13s from 2026-10-29 to 10-31 was a drain that a PR job started before it outlasted
     (`SIGNING_DRAIN_OUTLASTS_RUNNING_JOBS`). Its hold is its `admit.want` marker, gone when
     it is admitted, refused or killed. Before any of that wait, a signing job of the home repository reads
     `scripts/ci/glaeda-signing-hooks.txt` at its own commit (`SIGNING_HOOKS`, the list its claim gate reads) and is
     refused at once when that list does not name this hook: its claim gate would fail it after the drain anyway, so
     the run's Blacksmith job signs minutes sooner and no PR job waits behind it. A list it cannot read changes nothing.
     Admitted, the hook writes `GLAEDA_JOB_CLAIM=exclusive` to `$GITHUB_ENV`, and cmux's signing jobs check it
     before they touch the key, so a mini on an older hook never signs beside another job. A nightly promotion lease
     (`PROMOTION_LEASE`, `~/.local/bin/glaeda-promotion-admit --request-stdin`, which every runner-fleet stage
     installs) takes the same exclusive claim for one exact `promote-nightly-next` job before it starts a unique JIT
     listener; that job's job-started (`--promotion-lease`) adopts the held claim under the lease lock instead of
     taking its own, any other job on that runner is refused, and the lease lets the claim go once the adopted
     Runner.Worker has exited. The claim's holder stays while that adopted Runner.Worker lives even if the lease's
     supervisor dies, a listener that exits while ready with no job lets the claim go, and the next request stops a
     dead supervisor's leftover listener and removes its runner tree. See the helper's docstring for the request, receipt and withdrawal rules.
     Protected staging capture uses a separate `glaeda-capture-admit` policy from
     `~/glaeda-runner/scripts`, with the same exclusive holder and listener lifecycle.
     It admits only HQ main's `pr-capture-cloud.yml/capture` and
     `ios-screen-sharing-proof.yml/proof` for one exact run, attempt, workflow SHA and
     unique runner. No account secret enters the admission request. The helper
     rejects reserved hosts, dedicated-builder hosts and inconsistent capacity
     ledgers. HQ also restricts candidates to dedicated owned test Macs and verifies
     console, Secure Enclave and existing capture permissions before credentials.
     Its hook exports `GLAEDA_CAPTURE_LEASE_ID`, `GLAEDA_CAPTURE_CLEANUP_PATH`, the
     exclusive claim and hook digest. HQ pins the helper, shared lifecycle, hook and
     reservation parser bytes (`runtime_sha256`) and the quarantine-aware fleet
     `with-host-lock` (`host_lock_sha256`). The adapter refuses mismatched installed
     bytes, freezes the four runtime files per lease, and runs that immutable
     generation through cleanup despite OTA. HQ checks the readiness receipt before the protected
     credential step. The application source/artifact identity is a separate HQ
     binding; `source_sha` here always means the HQ workflow SHA.
     Capture's admission window is at most 900 seconds. Only a proven-unassigned
     listener can expire; an assigned job holds the whole host through its execution
     and cleanup. The workflow writes a version-1 cleanup receipt atomically to the
     exported path only after verifying its run-owned app/account state is removed.
     It binds lease_id, repository, run_id, run_attempt, source_sha, workflow, job,
     runner_name and `cleaned: true`. Missing/mismatched cleanup after worker exit
     quarantines the host and retains its exclusive holder, including after a
     supervisor crash. Before its listener starts it creates the shared
     `reservation.json` exclusively under `.reservation.lock`, with owner
     `glaeda-capture-admit` and its exact lease id. That durable marker survives
     holder death/reboot and holds ordinary runner, worker and `with-host-lock`
     admission until verified cleanup or proven-unassigned withdrawal removes it.
     The holder's ordinary five-day deadline never releases capture quarantine.
     Never kill the holder to clear that state. After protected
     cleanup supplies the verified receipt, a live supervisor releases naturally;
     `glaeda-capture-admit --recover LEASE_ID` recovers a dead supervisor only after
     checking that receipt and proving the old listener/worker gone. It cannot
     synthesize cleanup or unlock a live/unknown owner. The workflow's own timeout
     bounds active execution; it never converts failed cleanup into a free host.
     Detector: `scripts/test-glaeda-capture-admit.py` runs a fake listener against
     real flock tokens, including wrong identities, expiry, holder loss, runtime
     changes and cleanup quarantine. Set `HQ_CAPTURE_ADMISSION` to the companion
     `build-fleet/pr_capture/capture_admission.py` and run the two
     `test_real_hq_*_receipt_contract` cases to exercise real producer/consumer
     readiness and exported-claim checks for both workflows. Deployment requires both the Glaeda OTA and
     HQ fleet-helper receipts before any staging account run.
     The hook's `JOB_CORES` table gives a job its own measured
     cost where it is far from its class's: cmux-next's generated files, both autofix
     workflows' action exports and cmux-tui's `macos` 6, cmux-next's `fast-tier` (off the fast
     runner) and `daemon-test` 5, `cmux-scheme-compile`, the iOS builds, cmux-tui's `macos-relay`
     and `lint` and CI's `release-build` 3, the media tour and cmux-tui's `build` 2, CI's
     `cli-regressions` and hq's Go `test` 1. When units or a token are taken a cmux job waits for them, with no
     time limit, and never fails for capacity: GitHub has already handed the job to this
     runner and cannot move it. Every 2 s it tries again; it logs what it waits for and who
     holds it (`waiting (N s so far): all 2 canonical root tokens are taken (...); held by
     root-1: RUNNER JOB (run N); ...`) when that changes and every minute. It leaves a
     marker, `capacity/admit.want-<pid>` (the token kinds, or `units`, it lacks, since
     when, and who it is), so a later admission that needs one of those kinds waits
     behind it instead of taking a token the moment it frees, and the listener gate holds
     the runners whose next job would compete for them (see below). A job that waits too
     long in its runner's setup is cmux's owned-pool rescue's to move to Blacksmith, as a
     job queued too long is. Before 2026-09-28 it refused after 240 s: cmux PR #15160's
     compile admission was refused on cmux10s while two E2E builds on the mini's non-root
     runners held both canonical roots, and a newer compile took the root that freed
     during its wait. `--gui-wait N` caps the wait (then it refuses), for tests. A job that a
     fleet build waiting for `host.lock` (the build worker in `with-host-lock`, a lend drain)
     finds on arrival is not refused for it (`HANDED_JOBS_NEVER_FAIL_FOR_A_WAITER`): GitHub
     never moves a handed job, so a refusal failed it red (cmux run 41150189497's swift-test,
     2026-10-30). It takes its units as usual and the build gets the host when it ends; the
     listener gates stop the mini's idle runners meanwhile, so no further job arrives. A
     ci-step lease (`admit`) is still refused, and the build worker leases it elsewhere.
     Admissions on one mini are serialized for a moment (`capacity/admission.lock`),
     so two jobs never split the free units between them.
   - The toolchain check also requires `gh` on the job PATH: cmux's CI scripts call
     `gh api`, and a mini without it fails jobs midway instead of refusing them.
   - Every admitted job also gets a detached host sampler (`--no-telemetry`, or
     `GLAEDA_RUNNER_TELEMETRY=0` in the LaunchAgent's environment, turns it off). Every
     10 s it reads `ps` and the load average and splits the CPU between this job's
     process tree, the other runner slots' jobs, and everything outside them. It also
     takes one second of `iostat` (host CPU busy %, the ground truth that `ps`'s decaying
     %cpu misses for short-lived compiler processes, and disk MB/s) and counts processes
     running and in uninterruptible wait (disk or memory). Disk MB/s sums every disk
     iostat lists, mounted images included. Two more reasons mark a job contended: the
     host CPU averaged 90% busy while other runner jobs and outside work held a quarter
     of the cores, or uninterruptible waits averaged at least 4 and 30% of the cores. When the
     job ends it appends one line to `~/Library/Logs/glaeda-cmux-jobs.jsonl`
     (`glaeda-cmux-job/v1`): load mean and max, host CPU busy %, disk MB/s, the run queue,
     mean cores per bucket, `rss_footprint_peak_mib` (the job tree's summed physical footprint at
     its largest sample, read with `proc_pid_rusage` for the tree the same `ps` pass finds, so pages
     its processes share count once and compressed or swapped pages count too; null off Darwin or when
     no sample read it) and `rss_peak_mib` (the same tree's summed `ps` RSS, which counts shared pages
     once per process and leaves out compressed and swapped pages, so it reads high or low).
     Both are sampled, so a spike shorter than the sample period can be missed. Then the top five
     outside processes by estimated core-seconds, the other runner jobs seen, and a
     `contended` or `clear` verdict with its reasons. Processes are named by the kernel's
     executable name (`ucomm`, never argv) and user only. The log keeps its newest half past 16 MiB
     (the trim writes the kept half to a temporary file and renames it over the log under the
     append flock; a writer that locked the replaced file reopens, and a crash never empties the
     log). job-started's lines try the lock for about 200 ms and are skipped rather than delay a
     job. Completed lines' `roots` and `gui` are the last values read while the job's
     Runner.Worker was alive.
     `glaeda-fleet-status` reports it (source `jobs`). The sampler never refuses, delays
     or fails a job.
   - Job log schema. Every line has `schema` (`glaeda-cmux-job/v1`), `event`, `at` (unix
     seconds) and the job's identity: `host`, `runner`, `instance`, `job`, `class`,
     `workflow`, `repository`, `run_id`, `run_attempt`, `event_name`, `ref`, `head_ref` (the
     PR branch), `sha`. `event` is `started` (written at admission), `refused` (written by
     job-started's refusal path) or `completed` (the sampler's host record); a line without
     `event` comes from an older hook and is a `completed` one. Started and refused lines add
     `decision` (the admitted or refused text), `wait_s` (seconds in admission and capacity
     waits; null for a refusal before admission began), `units`, `roots` (root-k names) and
     `gui`. The completed line carries the same fields plus the host record; its `roots` is
     re-read from the runner's `.roots` file during the job, and `roots_admitted` names the
     admission set when take-root `--switch` changed it. With telemetry off
     (`--no-telemetry`, `GLAEDA_RUNNER_TELEMETRY=0`) no lines are written.
     A cmux compile admission may also write `RUNNER_TEMP/glaeda-compile-telemetry.json`.
     When its schema and run identity match, the completed line embeds a bounded `compile`
     object with cacheable tasks, hits, misses, hit rate, seed distance, compile, fetch and
     link seconds. Malformed or stale sidecars are ignored and removed by the job.
   - Per-job scratch (opt-in, off by default): with `GLAEDA_JOB_SCRATCH=1` in the runner's
     environment, an admitted job gets a sparse APFS image (`hdiutil`, no root, cap
     `GLAEDA_JOB_SCRATCH_SIZE`, default `220g`) mounted at
     `/Users/Shared/cmux-build-fleet/job-scratch/<runner>/job-<run id>-<attempt>`, and later
     steps get `TMPDIR=<mount>/tmp` and `CMUX_JOB_SCRATCH=<mount>` through `$GITHUB_ENV`.
     job-completed (after the job's leftover processes end) detaches it and deletes the image;
     job-started first drops any stale entry in this runner's own directory and, if one cannot
     be dropped, runs the job without scratch. Every failure is a hook line, never a failed job.
   - job-completed stops the sampler (it writes the job's line), releases the host lock
     (or the capacity share), kills orphaned `cmux DEV.app` processes whose executable was
     under a finished runner `_work/_temp/cmux-derived-data-tests-*` directory, ends this runner's
     leftovers (a process whose command runs from its `_work`, or a launchd-adopted orphan whose
     working directory is inside it and that has no terminal, plus their descendants; the
     runner's and glaeda's own processes, git maintenance, multiplexer and agent sessions with
     everything under them, and `~/.cache/git-repair/protected` are spared), runs the same
     disk pressure pass detached and always exits 0. One pass runs at a time per host
     (`~/.cache/glaeda-disk/hook-pass.lock`): a trigger at or above glaeda-disk's target is
     skipped, and triggers that arrive while a pass runs leave one `hook-pass.pending` the
     running pass serves with a single follow-up; both skips get a line in glaeda-disk's run log.
     Only that queued pass waits for a running job: every other `--pressure --apply` run (a manual
     one, the disk-pressure LaunchAgent's, idle-repair's, the hook's own floor evictions) reclaims
     out of band instead of queueing behind it -- the families no job owns
     (glaeda-disk `OUT_OF_BAND_FAMILY_IDS`, none under a runner's `_work`, nothing a live job holds
     open or names), with its reason in the run line's `out_of_band`. A run the floor needs (`FLOOR_HOLD`, or one of the
     gate's own floor callers) does not skip at once as `eviction_busy` when another eviction holds `evict.lock`: it
     waits up to `EVICT_WAIT_FLOOR_S` (120 s), never past what its caller allows (`GLAEDA_DISK_FLOOR_WAIT_UNTIL`,
     when half the gate's own timeout runs out) or the run deadline, and takes its turn if the holder
     releases, since the holder picks its own families and need not free what the floor needs. When the wait ends with
     the holder still evicting, the line says so and the holder's pass serves the floor. Manual and LaunchAgent runs
     above the floor still skip at once. The run line's `evict_floor_wait` is `took its turn` or `expired`. An exclusive signing job used
     to hold the queue for hours while every run in it freed nothing. The two-minute `glaeda-mini-health` agent repeats
     that ownership check when a post-job hook was skipped, and the listener gate sweeps its
     own idle runner's `_work` for such orphans every ten minutes (never while that runner has
     a Runner.Worker, and never without ps and lsof evidence).
4. Writes and loads `~/Library/LaunchAgents/com.teamleaderleo.glaeda.cmux-runner.plist`
   (runs `glaeda-hooks/listen.sh`, restarts after clean or failed listener exits,
   with launchd's ten-second throttle, and logs to
   `~/Library/Logs/glaeda-cmux-runner.log`). `listen.sh` runs `run.sh` under the listener
   gate (`glaeda-cmux-runner-hook listen`).
   - **Why a gate.** Without it, an idle runner keeps listening while the fleet has the
     host, so GitHub keeps handing it jobs that job-started refuses. Each refusal made
     cmux's rescue cancel and re-run the whole PR run. On 2026-09-25, 7 of 14 refusals
     in two hours were "a fleet build holds the host lock": the fleet-cas reader held
     cmux8s for 47 minutes, and hq worker builds hold a mini for about 20.
   - **When the fleet has the host.**
     - A process holds `host.lock` exclusively. The gate checks every 2 s with one
       non-blocking shared `flock`, which only an exclusive holder blocks.
     - Except a yielding build: a fleet build that writes its pid to `host.lock.yield`
       while it waits for or holds the lock (cmuxterm-hq's catch-up fill on the writer
       mini) neither stops the listener nor counts as a waiter, as long as `lsof` shows it
       and its own processes (descendants and their process groups: the fill passes the
       lock fd to its build) are the only fleet processes with the lock open. A fill
       waiting behind another fleet build yields nothing, so that build still stops the
       listener. The gate keeps that verdict for 30 s, since `lsof` is not free. A job that meets a
       yielding holder writes `host.lock.preempted` (`{by, at, pid}`, so the fill can tell
       the note is about itself), sends it SIGTERM and waits for the lock: 15 s under the
       capacity admission lock (half of what another admission waits for it), 90 s on the
       single-runner path. Then it runs. A pid without the lock open is never signalled.
     - The signing runner also listens through `host.lock.yield-signing`
       (`SIGNING_PREEMPTS_THE_SLOT`). The catch-up fill writes it for its whole slot:
       the slot yields to no ordinary job, but a trusted-next-signing job preempts it the
       same way. Before this, cmux15's signing listener stopped for each 20 min slot
       (2026-11-29, 02:57:40Z to 03:17:22Z), and NOW read "glaeda-trusted-next-signing
       1 of 2". The signing gate also leaves the slot out of its waiters. Every other
       runner still waits for the slot.
       A fresh DerivedData seed saves more PR compile time than one more main fill, which
       a quiet tick redoes from the compile cache.
     - A reservation is active.
     - With weighted capacity only: a process waits for the lock. The gate checks with
       `lsof` at most every 30 s, because each call costs about 0.3 s of CPU on a mini.
       This hook's own processes never count as waiters (another runner's job-started,
       a lock holder, a gate). A stop needs the same waiter pid in a second, fresh
       reading.
   - **When the mini cannot fit the runner's next job** (weighted capacity only).
     - A side runner stops when every capacity unit is taken.
     - A root runner stops unless the mini could admit a compile: at least 5 free
       units, and a free persistent-dd token and canonical root. GitHub hands a root
       label's job to any idle root runner, so before this a root runner beside one
       running compile and a light job took the next compile and refused it (90 of about
       400 refusals on 2026-09-25). The gui token is no reason to stop: a compile needs
       none, and holding for it kept second roots idle while roots were the bottleneck.
       An app-host shard that meets a taken gui token waits for it instead of refusing.
       (cmuxterm-hq#661, Workstream 7.) A side runner listens with one unit free, so
       a costlier side lane (cmux's release-build, reload-build, cmux-tui) that finds
       fewer units than it needs waits for them instead of refusing, as does a root
       runner that lost a race for its units.
     - Every runner but the gui runner (its reserve, below) stops while a job already
       admitted to this mini waits for units (`admit.want-<pid>`), a root runner also while one waits for a canonical root or
       persistent-dd, and a gui runner while one waits for the gui token or a root. That
       job goes first, so a job taken now would only queue behind it.
     - A gui runner (`--gui-runner`, below) stops while the gui token is taken, every
       canonical root is taken, or every unit is. Only it carries the gui pool label, so
       holding it keeps no compile off the mini, and GitHub hands the GUI job to another
       mini's gui runner instead.
     - **The gui runner's reserve.** While the gui runner has no job and nothing but
       units holds it (not the fleet, heat, memory pressure, a locked console, the gui
       token or the canonical roots), its gate holds an flock on
       `capacity/<gui token>.reserve`. Every other admission (runner jobs, ci-step
       `admit` and `fits`) and every other runner's gate then leaves one unit free
       (`GUI_RESERVE_UNITS`): a root runner listens with 6 units free instead of 5, a
       session runner with 7 instead of 6. The gui runner's own job takes the unit: one
       that fits in the reserve goes ahead of a side job waiting here for units, which
       could not have taken that unit, and a job waiting for units is no reason to hold
       the gui runner. The gate keeps the reserve through its new job's admission (until
       the job's holder runs) and then lets it go, so the other lanes get the unit back
       while the job runs. A costlier gui-label job (cmux-next's `swift-test`, isolated at
       4) waits its turn for its 4 units like any job, the reserved one out of other
       lanes' reach meanwhile; what helps it most is that its runner now listens through
       CPU saturation and through other lanes' waiters, so it queues on a mini, ahead of
       later jobs, instead of in GitHub's queue. A reserve never makes a job unfittable
       (one that needs the whole mini ignores it, and the fast tier, which takes no unit,
       keeps none), and a flock dies with its gate, so a mini with no gui runner, or a
       stopped one, keeps nothing. Before it, side and root jobs filled every unit on the
       minis and the gui runners sat held as full: on 2026-10-21 about 6 of 13 gui
       runners listened and gui-label jobs queued 1.5 to 3 h.
     - The CPU saturation marks (pause at 95% busy, resume below 90%; 85/80 until 2026-11-19) apply to the host's
       CPU busy averaged over the last 60 s (`GATE_CPU_WINDOW_S`, bounded to 30-60 s; 0 goes
       back to one `iostat` second), read from the kernel's CPU tick counters on the gate's
       own looks every 10 s (`host_cpu_ticks`, one mach call: no process, thread or wait),
       and kept current through a job so the look after it averages the last minute. A
       single one-second sample of a mini running compiles swings 60-100%, and the gate
       crossed both marks about once a minute (glaeda#1751's 10-29 measurements). The
       gate's first look after it starts or reloads, before a read lies in the window,
       still takes one `iostat` second.
     - **Per-mini gate settings** (`config/runner-gate.json`, schema `glaeda-runner-gate/v1`).
       Whether the CPU marks hold a mini's listeners at all is declared per mini in this
       repository: `defaults.cpuHold`, and `hosts.<hostname -s, lowercased>.cpuHold` with an
       optional `until` (UTC) past which the entry is ignored, so a trial ends by itself. The
       gate reads the file from the release glaeda-update installed
       (`~/.local/state/glaeda/update/generations/<current>/glaeda/config/runner-gate.json`)
       at most once a minute and logs a change once ("the CPU hold is off on this mini"), so a
       setting reaches a mini through the normal release and promote flow with no `--apply`
       and no environment variable. With the hold off, the listeners are admitted by units,
       memory pressure, heat, disk and the fleet's holds, as the gui, session, freshness,
       nightly and gateway runners already are. A missing or unreadable file keeps the hold on.
       Since 2026-10-30 the default is off: in an A/B (glaeda#1757), three std minis with the hold
       off started 15% more jobs per mini-hour than three matched controls, with no rise in
       failures, no slower normalized p90 and shorter nightly waits; the units ledger and memory
       pressure were the binding limits. Reserved minis keep the hold by host entry.
     - **Overload hold** (`overloadHold` in the same file, on with or without the CPU hold). A
       side or root listener stops while the 1-minute load is at least `pausePerCore` times the
       cores (2.0) and CPU busy is at least `cpuAtLeast` (95%; 80% until 2026-11-19), and listens again below
       `resumePerCore` (1.5). Without the CPU check, the old load-only gate held 578 runner-hours on
       09-28 at 34-59% CPU. On 2026-11-05 the units ledger let cmux8s-14 take jobs at loads of
       90-122 on 14 cores while other Macs idled. The gui, session, freshness, nightly and
       gateway runners are exempt, as they are from the CPU hold, because their labels have few
       other runners. A hold longer than `GATE_LOAD_MAX_HOLD_S` (30 min) listens anyway until the
       load falls, so no label is stranded. `false` turns the hold off, by default or per host.
     - **Host load cap** (`HOST_LOAD_CAP`; cmuxterm-hq#12331's `CMUX_CI_HOST_LOAD_CAP` at the
       listener). The controller's cap keeps ci-steps off a host whose mean 1-minute load per core
       over 2 minutes is above 1.5 while a capable host is under it, but GitHub jobs reach a mini
       through this gate: on 2026-11-16 at 23:5xZ cmux21 ran at 6.4x its cores and cmux22 at 5.5x
       while other Macs idled. A side or root listener on a mini over the cap (the mean of the gate's
       own `getloadavg` reads over 2 min, at least 30 s of them) takes no new job while another
       host's listener keeps up with its label. The evidence is the build controller's
       workflow_job feed (`/v1/github/actions?repo=manaflow-ai/cmux&recent=600` over the tailnet:
       no GitHub quota, no token), read at most once a minute per mini in a thread and shared by
       its gates through `load-cap-feed.json` in the state dir: another host's runner has run a job
       whose labels this runner carries (running, or done in the last 10 min), and no job it could
       take has waited `HOST_LOAD_CAP_GRACE_S` (120 s) for a runner. The moment one has, or a
       nightly or promotion job (urgent) or one whose labels name this host (pinned) queues, it
       listens, so when every capable host is over the cap the job still runs where it fits. A feed
       that cannot be read, has had no delivery for 10 min, or shows no other host serving the
       label holds nothing. It only defers: nothing is refused or failed. The gui, session,
       freshness, nightly and gateway runners (which carry the measurement clients) are exempt.
       `hostLoadCap` in `config/runner-gate.json` sets the cap (a number, `false` for off) by
       default or per host; `CMUX_CI_HOST_LOAD_CAP` in the runner LaunchAgent's environment wins,
       and `off` or 0 turns it off.
     - **The signing listener is never held off by load** (`SIGNER_FIRST`; Leo: "Nightlies come
       first on the fleet."). The `--trusted-next-signing` runner skips the load cap above and the
       CPU and overload holds of `saturated()`: the load on a signing host is PR work, which yields
       at its own admission, never the signer. On 2026-11-21 ultra1 (the fastest signer) stopped
       its idle signing listener again and again at load 45 to 73 on 30 cores while cmux15 alone
       signed 3 min slower. Memory pressure, disk, reservations and drains still hold it.
       It also listens on a mini whose capacity units are all taken (as the nightly slot does): its
       job waits at admission as a nightly waiter (`FEED_FIRST`, `SIGNING_DRAIN`), no new PR job
       takes a unit from then on, and running jobs finish untouched.
     - **Which labels a gate reasons with** (`cap_labels`; hq#16433, hq#16544). Every feed read
       above filters the queue with `set(job["labels"]) <= cap_labels`, so a gate that understates
       its runner's labels sees none of the work it could take: on 2026-11-21 two austin minis'
       `-glaeda-1` receipts read side-light while GitHub dispatched side-std jobs to both, and
       neither reserved, listened urgently or answered a starved job of that label. `receipt.json`
       records the labels an install last *asked* GitHub for (it stamps "GitHub labels could not be
       read; re-registering with the supplied token" when it could not confirm them), so the gate
       unions in what GitHub was *seen* to dispatch here: GitHub hands a job only to a runner whose
       labels cover every `runs-on` label, so a dispatch in the feed is proof of a label, never a
       claim to one. The feed's window is minutes, so each sighting is also written down per runner
       in `observed-labels-<runner-dir>.json` in the state dir (label to last sighting, bounded at
       64 entries and 16 KiB) and kept until GitHub stops dispatching it for 7 days
       (`GLAEDA_RUNNER_OBSERVED_LABEL_TTL_S` in the runner LaunchAgent's environment, seconds); a
       real relabel away from a label stops its dispatches, so the TTL is what retires it. This
       only ever widens what a gate *considers*: admission (`take_capacity`) reads no labels, and
       GitHub alone decides what reaches a runner. The one answer that reads a label to keep
       *less* room - a simulator runner listening at its own fit instead of the side label's
       costliest job (`IOS_SIM_OWN_FIT` above) - reads the live feed window only, never the
       remembered set. The gate's state file publishes the disagreement as `label_drift`.
     - **Memory cap** (`MEMORY_CAP`, cmuxterm-hq#12838). The 16 GiB minis (cmux17, 18, 21, 22)
       showed macOS's "out of application memory" panel running 4-6 jobs: on 2026-11-16 at 22:34Z
       cmux17's JetsamEvent killed a dozen daemons for low swap while eight `swift-frontend`
       processes held 2.8-6.5 GiB each. The memory-pressure hold reacts only once Darwin is already
       compressing and swapping. So an idle listener also reads what a new job could get without
       compression or swap: free, purgeable and file-backed pages (one `sysctl`).
       Under `needPct` (5% of the RAM, so over 95% used; a fixed 4 GiB until 2026-11-19), or at memory pressure level 2 or more, it takes no new job, and listens
       again at `resumePct` (10%, 90% used) and normal pressure. It never strands or fails a job; it only
       defers. While another host's listener keeps up with the label (the load cap's feed) it
       holds. An urgent or pinned job queued, a job of its label waiting `maxWaitMin` (10), or a
       hold that long with no other listener known to keep up, and it listens until memory
       recovers: the job runs here, slower. When memory recovers, one held listener on a mini resumes at a time, 90 s apart (`mem-cap-start` in the state dir), as a new job's compile peaks minutes after it starts; `maxWaitMin` above 60 is not a setting. The nightly, freshness, gateway and dedicated runners
       are exempt; the gui and session runners are not, as they are held for memory pressure too.
       **Swap used** (2026-11-21): the same hold applies while swap used is `swapUsedPct` (50) of the swap total or more
       and at least `swapMinGiB` (2), and listens again under `resumeSwapUsedPct` (35); unreadable swap holds nothing, `swapUsedPct` 0 or
       `GLAEDA_RUNNER_SWAP_USED_PCT=off` (or a percent) in the runner's environment turns it off or sets it. a 48 GiB mini (14
       listeners) reached load 527 with 20.5 of 23.5 GB of swap used while pressure and reclaimable memory looked fine; macOS's
       out-of-application-memory alert then wedged the GUI. It changes no capacity (listeners, 90%/95% targets); it only defers new starts.
       `memoryCap` in `config/runner-gate.json` (`true`, `false`, or a dict of `needPct` or `needGiB`,
       `resumePct` or `resumeGiB`, `maxWaitMin`, `swapUsedPct`, `resumeSwapUsedPct` and `swapMinGiB`; GiB wins) sets it by default or per host; `GLAEDA_RUNNER_MEMORY_CAP=off`
       in the runner LaunchAgent's environment turns it off.
     - **Starved-job reserve** (`STARVED_RESERVE`, cmux#45614). A large job can starve behind
       smaller ones that share its units: on 2026-11-17 cmux NEXT DEV's DMG build
       (`glaeda-std-xcode-26.6`, a compile, 5 units) queued 23 min with no std runner listening,
       because every std mini had 3-4 of 14 units free and side, session and fleet-step jobs took
       each unit back as it freed. Nothing was down. Now a root runner's gate, held off by units
       while a job it could take has waited `afterMin` (10) in the controller's feed (the load
       cap's), holds `capacity/starved.hold` on its mini's turn: `spreadMin` (20) times a stable
       hash of the host and the job, so one mini goes first and others join only while the job still
       waits (about one more every spreadMin divided by the std minis). While it is held, every other listener on the mini except the root runners and
       the freshness slot, and the fleet step fit (`step_fits`), leave `root_fit_units()` free
       beside their own need. Admissions never count it, so no job already taken is refused or
       made to wait; running jobs finish, the units drain to the compile's need, and the root
       runner takes the job. The hold ends when its runner takes a job, no takeable job has
       waited long enough, the root runner is held for something other than units, the feed
       cannot be read (fail open), or after `maxHoldMin` (30), after which that job never gets
       this mini's hold again. `starvedReserve` in `config/runner-gate.json` (`true`, `false`, or
       a dict of `afterMin`, `spreadMin` and `maxHoldMin`, each at most 120) sets it by default or
       per host; `GLAEDA_RUNNER_STARVED_RESERVE=off` turns it off. The gate logs each hold and
       release, and a held-off listener's line says "N are kept for a starved job of a root
       runner's label". Before a hold starts, one unauthenticated read of the public job on GitHub
       confirms it still queues: the feed can keep a job cancelled before it started as queued for
       hours, and a job GitHub says left the queue never gets a hold here. A read that fails holds
       nothing; that job is asked again a minute later at the earliest, and after a 403 or 429 no
       job is asked about until GitHub's rate-limit reset (the gates of a mini share one 60-an-hour
       address). The read runs on its own thread, so it never holds up a gate step.
     - The gui runner is never held for CPU saturation (95% busy), only for memory
       pressure: its jobs come one per mini and are admitted by units like any other,
       and the CPU mark held it whenever the other lanes kept the mini busy. Nothing
       local says whether gui jobs are queued, and the gate polls no GitHub API, so the
       exemption is unconditional. A session runner is exempt the same way: its label has
       only these runners, and on 2026-10-29 the CPU mark held every one of them off on
       every std mini while a daemon test queued on `glaeda-session-std-xcode-26.6` for
       hours with no session runner online.
     - A session runner (`--session-runner`, `guiRunners` above 1) carries only the session
       pool label and stops while fewer than 6 units are free (`--fit-units 6`, the costliest
       of its jobs: generated files and action exports), a job here waits for units, or the
       console is locked. **SESSION_FIRST:** when units are what holds the session runners
       off, one of them per mini (the holder of `capacity/session-first.lock`, an flock that
       dies with its gate, is handed to the new gate on a reload, and is kept through the
       runner's own job, whose admit.want marker exists only once it waits) listens anyway. Before, the side runners won the race for every
       unit that freed up on a busy mini: on 2026-10-29 no session runner listened anywhere
       and a daemon test queued on the session label for hours. Now GitHub hands that runner a
       session job only when one is queued, the job waits here for units, and its admit.want
       marker (`"lane": "session"`) holds every root, side and session runner on the mini and
       every later admission until it is admitted, so the next units that free up are its.
       The priority lapses `GLAEDA_RUNNER_SESSION_FIRST_S` (default 20 min) after the job
       began to wait, so one stuck session job cannot starve the side lanes; it keeps trying
       for units like any job. No units are reserved while no session job waits, and running
       jobs are never touched. Its jobs (cmux-next daemon tests, generated files, action exports,
       the pr-media tour) need the logged-in session but neither the gui token nor a root, so
       a console job holding them is no reason to idle it. It never gets a console job: the
       gui label is the console gui runner's alone. Tours are `isolated` like the rest: each
       captures only its own app's window and never activates it, and the workflow holds the
       tour's tag for the job (cmux `scripts/ci/media_tag_lock.py`), so tours of different pull
       requests run side by side, as many as the mini's units allow.
     - A fast runner (`--fast-runner`, below) looks only at the two fast tokens
       (`capacity/fast-0.token`, `fast-1.token`): it stops while either is taken or a job
       here waits for one, and listens with every shared unit taken. No other runner,
       `fits` or `admit` counts the fast tokens. The host lock, reservation, drain,
       saturation holds and disk cleanup warnings apply to it as to every runner.
   - **When the console session cannot run GUI tests** (gui runner only). GUI jobs run
     in the console user's session, and a mini whose auto-login session is screen-locked
     (display sleep, then the lock) or sits at the login window fails every one
     (cmuxterm-hq#757). The gate reads `ioreg -n Root -d1` (`IOConsoleUsers`:
     `kCGSSessionOnConsoleKey`, `CGSSessionScreenIsLocked`; Root's `IOConsoleLocked`) at
     most every 30 s and holds the gui runner while the session is locked or no user is
     logged in. The same check refuses at job-started any job on the gui runner or of a
     `gui` class (`refused: console: ...`, before any capacity is taken), so cmux's
     rescue re-runs it elsewhere, and makes `take-gui` give way (exit 3), so test-e2e's
     build leaves its tests to the `test` job. A job with no other runner whose own
     `take-gui` step skips its console steps (`CONSOLE_SKIPPERS`: the cmux-next
     frame-pacing `bench`) is admitted as `light` instead of refused, so its `take-gui`
     gives way and the nightly skips rather than fails. An unreadable state changes nothing;
     `GLAEDA_RUNNER_CONSOLE_GATE=0` in the runner LaunchAgent turns it off.
   - **When free disk is under the housekeeping target** (every runner). The gate reads the runner's
     `--min-free-gib` and warns, starting the bounded background cleanup at once (a pass of its own at most
     every `GATE_DISK_REPASS_S`, 60 s; one already deleting under `evict.lock` is joined, not duplicated).
     It keeps listeners online, never arms the Worker-exit freeze for a disk reading, and has no disk resume
     hysteresis. Unresolved warnings repeat at most every 30 minutes. The builder reserve remains a cleanup
     target. Job admission retains its existing measured job-growth floor (normally 20 GiB), tour and dedicated
     builder requirements, and single-job disk-low ledger, all warnings; this change adds no hard-stop threshold.
     **A disk floor never holds a listener or pauses work for more than seconds (`DISK_RECLAIM_NOW`; Leo,
     2026-11-18: disk floors trigger reclaim and wait seconds).** Free disk under one job's measured peak
     (`GLAEDA_RUNNER_JOB_DISK_GIB`, 20 GiB; `DISK_SHORT_RECLAIM`) or under 10 GiB plus one runner job's p95
     (`glaeda-runner-job-disk.json`) for each job in flight, each idle listener sorted before it, and the next job
     (`RUNNER_JOBS_DISK`) makes an idle pool runner start reclaim at once aimed at what it lacks, wait at most
     `DISK_RECLAIM_WAIT_S` (30 s) for that room before its listener starts, and then listen whatever was freed.
     These readings used to hold the listener (`DISK_SHORT_HOLD`) and space evictions 15 minutes apart, which idled
     units while jobs queued (ci-dash, 2026-11-18: cmux17 lost 4.2 unit-hours to the disk floor in 30 minutes).
     job-started's whole disk phase (floor eviction, the disk ledger's turn, the pre-job target) shares the same
     30 s budget, down from 300 s. A running job is never stopped or frozen for disk; the nightly's own listeners,
     dedicated builders, gateway runners and runners with no floor are exempt from ordinary disk holds.
     A Nightly or dedicated listener with a configured floor holds new jobs only if its own runner volume is
     measured below the existing 10 GiB hard floor (`NIGHTLY_DISK_EMERGENCY`). It starts normal background reclaim
     then listens again at 10 GiB, not the larger reserve. An unreadable sample does not hold it, and a live job
     is not stopped. This covers a worker dying while writing its diagnostic log before job-started can reclaim.
     One reading is no floor but a full disk: free disk under 10 GiB (`RUNNER_JOBS_FLOOR_GIB`, the
     controller's hard floor) plus one runner job's p95 (`glaeda-runner-job-disk.json`, 5.3 GiB: 15.3 GiB;
     `full_disk_gib`), or under the runner's own job peak when that is lower (a small runner's 8 GiB). That is the
     test the build-fleet worker beside the runners pauses its claims by (`claim_paused disk`: one job's growth above
     the hard floor), so a disk the fleet is paused for takes no runner job either (`FLEET_PAUSE_FULL`, 2026-11-22:
     two build Macs held 5 and 4 runner jobs at 12.3 and 1.3 GiB free while the fleet had paused both, every runner
     there lost its connection mid-job, and the fast tier went 2 pass / 41 fail). With no readable p95 the line is the
     hard floor alone. No job fits there and one taken fails with ENOSPC, so the gate reclaims and holds
     its listener (`holding the listener off: disk full ... (DISK_FULL_NO_LISTEN)`, logged once per hold), and a
     full disk seen during a job stops the listener at that job's end, as a reservation does; the job runs on. It
     listens again once reclaim or the other jobs' ends bring the disk above the hard floor. An unreadable disk
     holds nothing. job-started applies the same line to the job it was handed (`DISK_FULL_REFUSES`, 2026-11-22: a listener
     already online kept taking jobs on cmux17 at 9 GiB beside 8 more, 160 of 646 jobs in a day saw under 1 GiB, and
     the runners' `_diag` ENOSPC dropped every runner on the mini): after its disk phase and again once capacity is
     held, under the line or with free disk unreadable it refuses the job before any step (`disk full: ...
     (DISK_FULL_REFUSES)`) and lets the host lock go, so the rescue re-runs it on a runner with room. The same runners
     are exempt as from the hold, and nightly jobs keep their own reserve. 2026-11-18 19:46-19:55Z: cmux18's listeners started at 8.5 GiB free beside five jobs, which
     wrote it down to 1.8 GiB while the lent fleet worker sat at `claim_paused disk` with suites queued 4-5 h.
     **A fleet suite step goes first on a lent mini's disk, for at most 15 minutes per wait (`SUITE_FIRST_HOLD`).**
     The PR jobs on a lent mini took every GiB a job's end freed, so a fleet suite step (20 GiB growth plus the
     10 GiB hard floor) waited for disk for hours. The decision, verbatim: "A pool listener on a lent mini holds
     while a fleet suite step there waits for disk, but for at most 15 minutes per wait. After that, the PR job starts
     anyway, because macOS PR CI has no [cloud] overflow right now. Log each hold and its length." While the fleet
     worker is paused for disk, holds no job and has less free disk than the controller wants for a step it would place
     there, it keeps `capacity/fleet-disk.want-<pid>` fresh (`FLEET_DISK_WANT`: `since`, `want_bytes`; no admission
     waiter, so no turn order waits on it; stale by age or a dead pid). An idle pool listener's gate then holds while
     free disk is under `want_bytes`, at most `SUITE_FIRST_HOLD_S` (900 s) from the wait's `since`, and its reclaim aims
     at `want_bytes`. A wait seen during a job only arms the stop at that job's end, as a full disk does; the job runs on.
     The nightly's own listeners, a dedicated builder, a gateway runner and a runner with no floor never hold for it.
     After the bound it listens until that wait ends; a new wait may hold again. The detector is the gate's own pair of
     lines, `suite-first hold started: ... (SUITE_FIRST_HOLD)` and
     `suite-first hold ended after N s: room|bound|wait gone (SUITE_FIRST_HOLD)`; the hold's reason itself is the same
     words every poll, so `holding the listener off: ...` is logged once per hold.
     Pattern, *reservation counted twice*: a reservation for space a job will write must shrink as the job writes
     it, or the bytes count once as gone from free disk and again as reserved (2026-11-17 12:36Z-12:55Z: cmux17,
     cmux18, cmux19 and cmux21 held side-std listeners at 25-35 GiB free with every idle cache deleted while 160
     side-std jobs queued under 60% CPU). So a running job is charged `max(0, p95 - written)` (`RUNNER_JOB_WRITTEN`):
     its own sampler measures the growth of its runner's `_work` and of the `spm-scratch` its packages link, every
     3 minutes with a bounded `du`, capped by its own free-disk drop, and writes it to
     `~/.local/state/glaeda/cmux-runner/job-written/written-<runner>.json`; a gate trusts it only for that live
     `Runner.Worker` and for 9 minutes, else charges the full p95. A pid and a freshness window do not name a job
     (a late sampler, or a next job whose Worker reuses the pid, read the earlier job's record as its own), so
     job-started draws a per-job nonce into `job-written/nonce-<runner>.json` with the Worker's pid and start
     identity (a pid reused before the next job-started is not that Worker): the sampler writes it into every
     record, writes only while it is still the runner's current nonce, removes a record (and, the job over, the
     nonce) only when it carries its own, each under a per-runner flock, and a gate trusts a record only with the
     current nonce for that Worker.
     A record discounts disk the gate admits work against, so only the hook's own counts: `job-written/` is made
     0700, both files are written 0600 without following a symlink, and a gate reads (and cleanup removes) only a
     regular file of its own uid with no group or other access in a directory that is the same; a record in the
     state directory itself is never read. Jobs run as the hook's user, so this keeps out records that are stale,
     foreign, loose or linked, not a job that sets out to forge one. The detector is the gate's reclaim line: a
     `RUNNER_JOBS_DISK` reclaim whose free disk is well above the floor with no `less ... already wrote` is a
     reservation that is not shrinking.
     `glaeda-disk --pressure` reads the highest floor among the user's runner hooks and starts freeing at floor
     + 4 GiB, up to floor + 20 GiB (never past half the disk). Cleanup can run during CI and protects live work.
     cmux CI's hot tier (parked PR builds,
     seeds, kept builds) ages in host CI jobs since last use rather than hours: under pressure an
     item used in the last 30 minutes stays; older parked PR builds and other reproducible hot
     state are then ranked by reuse distance and idle time until the target is reached. Pressure
     keeps one current seed per root; an idle sweep keeps two and uses the activity thresholds.
     From 11,393 job starts
     on 13 minis (2026-09-26..29) a PR's next job on the same host came p50 6, p90 76, p95 189 jobs
     later (0.4, 5.2, 15.5 h), so an item idle only because the fleet is idle stays. cmux CI's
     SwiftPM scratch (`ci/spm-scratch/<fingerprint>`, `owned_spm_scratch.py`) is its own family:
     a directory a job holds by its `<fingerprint>.lock` flock stays, the rest ages like any cache
     and goes whatever its age below the emergency floor, deleted only under that lock (cmux9s,
     2026-09-30: 31 GiB of it unheld while glaeda-disk found 0.0 GiB to free and every job was
     refused at 21.9 GiB free). The cmux-next workflow's `~/Library/Caches/cmux-next-ci` has an
     LRU size cap (`cmux_next_ci_cap_gib`, default 40 GiB, hosts with enrolled runners): over it, a
     pressure run takes its least recently used generated output, and whole states no enrolled runner
     owns, whatever their age, back down to the cap, keeping every in-use veto ([CMUX_NEXT_CI_RETENTION.md](CMUX_NEXT_CI_RETENTION.md); cmux11s,
     2026-10-21: jobs refused at 21 GiB free with 78 GiB there and nothing reclaimable).
     Over all of these sits one host **cache budget** (`cache_budget`, default `35%` of the volume): every
     build-cache family together (seeds, kept and parked builds, spm-scratch, admission roots, runner build
     output, Xcode DerivedData, cmux-next-ci, hq's fleet cache, and the fleet Xcode CAS's node store and local
     CAS, sized from `glaeda-fleet-cas-prune`'s report of its last run, measured again by a plan-only run
     whenever that report is over 2 h old). Only a `--pressure` run applies it;
     a report, `--json` or a plain `--apply` never does. Before its survey the run sizes the families from
     the snapshot (paths deleted since are dropped): over the budget, the volume is under pressure whatever
     its free space, and its warm families (admission roots, runner build output, Xcode DerivedData, journey
     builds) are judged on a 1 h idle window. After the survey, the sizes it just took decide how much goes:
     the fleet CAS is capped first (`--cap-only`, both stores at 2.5% of the volume; a missing object is
     fetched again, never rebuilt), then warm build state past 1 h idle goes by value (space per rebuild
     minute, idle longest first) after everything already due, keeping every in-use veto and fresh process
     evidence per item, until the caches are back under 90% of the budget. The budget never shortens
     cmux-job-cache's half-day minimum, a media host's warm tour slots, or the 12 h window of a canonical
     root's admission DerivedData without its token file.
     The caches also give back what keeps `cache_budget_free` (default `30%`) of the volume free, whichever
     asks more, but only up to what the survey found reclaimable in those families: the rest of that
     shortfall is no cache's to close, so it is reported (`free_short_left_gib`), and the next pass (within
     6 h) counts only the shortfall beyond it, so a disk whose non-cache use alone is over 70% is not
     forced into a pressure pass every time. The run line's `cache_budget` and the health summary's `cache_budget` rows show
     used against budget per volume and family (cmux13s, 2026-11-17: 58 of 460 GB free with every family
     inside its own window).
     The budget also counts the build state no family held before 2026-11-18, each going once it is stale
     (untouched 12 h, `BUILD_STATE_STALE_HOURS`, with no live job): the release builder's slot DerivedData
     under `build-fleet/xcode/<slot>` (its slot `lock` held or naming a live pid keeps it), the shared
     SwiftPM `source-packages` stores under `build-fleet/ci` and `ci-ios-packages`, each runner's
     `_work/_tool` and `_work/_update` (a job on that runner keeps them), its `_diag` logs and the
     `bin.<v>`/`externals.<v>` versions its `bin`/`externals` links no longer name. Home-scratch, retired
     runners and interrupted deletions count too, by their own folders only. An aside tree kept because
     its git work changed while it was bundled goes back to its path once it and its marker sat untouched
     7 days, with no process in it and its path free, and its family judges it again.
     Every held item in the dry run (`--json`) carries `hold`: what holds it (`by`), its last use, its
     window and whether it is `stale`; the top-level `held` sums held bytes by reason and stale bytes apart.
     A fleet lease no longer turns any of this off: with a readable active lease every rule runs as on an
     unleased host, and only the leased job's own paths stay (named by its lease or job markers, or open
     or named by its processes). Use since the lease began no longer counts: runner jobs admitted before
     a drain lease keep writing after it begins, and what they leave is theirs, not the lease's. To keep
     a path through a lease, name it in the lease. An unreadable reservation list still fails closed to
     floor-only eviction.
   - **Stopping.** After two idle polls in a row, and one fresh look right before the
     signal, the gate sends `SIGINT` to the runner's `Runner.Listener`. Disk never stops a
     listener (`DISK_RECLAIM_NOW`). For the holds that remain, while a job runs the gate watches
     its `Runner.Worker` and stops the listener at its exit (`JOB_END_FREEZE`): the listener asks
     for its next job as soon as the Worker exits and got one 2 s later, inside one 2 s poll
     (cmux9s, 2026-09-30: four in 34 s on one runner).
     - The listener's graceful exit ends its session, and GitHub shows the runner as
       offline.
     - With no listener running (`run-helper.sh` between listeners), the gate sends
       `SIGTERM` to the whole runner tree instead.
     - A runner with a job (a `Runner.Worker` under its tree) is never stopped, and
       its polls don't count toward the two.
     - Neither is a listener taking a job: from its `Acknowledging runner request`
       diag line until that request's Worker finishes or its acquisition fails. A
       SIGINT in that span loses the job, and GitHub fails it 10 min later with "lost
       communication". The gate freezes the listener (`SIGSTOP`) for the last look at
       its diag and Worker, so it cannot acknowledge a request between the look and
       the signal, then signals and thaws it. The runner handles SIGINT on another
       thread after the thaw, so a message it had already received in that instant
       can still be acknowledged: milliseconds, where the old gap was seconds. The
       acknowledge line exists only while GitHub sets the runner's acknowledge flag.
       An agent stop still cancels a running job but waits out an acquisition.
     - Nor is a listener in its first poll: for `GATE_FIRST_POLL_S` (60 s, the broker's
       50 s message poll plus margin; `GLAEDA_RUNNER_GATE_FIRST_POLL_S`) after the gate
       starts it, a hold waits. GitHub
       can hand a queued job to a new session before the listener has seen it, so no diag
       line shows it, and a stop that cancels that poll loses the job: GitHub retries the
       gone session and fails the job 3 min later with "The job was not acquired by Runner
       of type self-hosted even after multiple attempts" (cmux14's root runner, 2026-10-12:
       session at 03:46:41, stopped at 03:46:44). The job can come any time in that poll:
       on cmux7s's roots (2026-10-21) one queued 25 s in was lost to a stop at 30 s. A job
       that arrives on a full host is refused at job-started in seconds and rescued instead.
     - **POST_JOB_POLL.** A listener's poll after its own job is a first poll too: when the
       Worker exits, the listener goes `JobState: Online` and opens a new message poll at
       once, and GitHub hands a queued job to it within a second. For `GATE_FIRST_POLL_S`
       after a job's end a hold waits the same way. Only a JOB_END_FREEZE stop goes at once,
       and only when the frozen listener's diag shows it never went Online after the job.
       If the freeze came too late, or never came (the job-end marker seen after the Worker
       exited, a cancelled job whose Worker was killed before job-completed ran), the hold
       waits that poll out. A reload also waits while the job-end marker stands: job-completed
       installs a staged hook as the job ends, and a gate re-executed then met the job's end
       with no freeze armed. On 2026-11-17 these stops cut the Online polls of session runners
       on std minis while daemon tests and generated files queued for over an hour on
       `glaeda-session-std-xcode-26.6`, and GitHub cancelled those jobs as not acquired
       (cmuxterm-hq#12960).
     - A listener that hasn't exited after 60 s is killed, unless a job slipped in.
   - **Restarting and logs.** The gate starts `run.sh` again after two free polls and,
     once it has stopped a listener, a whole free `GATE_RESTART_FREE_S` (60 s,
     `GLAEDA_RUNNER_GATE_RESTART_FREE_S`; a hold restarts the count): each stop can lose a
     job just handed to the session, and a hold back within seconds made a start and a
     stop 30 s later (cmux7s roots, 2026-10-21, three times in an hour). While
     it waits it logs `glaeda-cmux-runner-gate: holding the listener off: <why>`, and
     `--apply`'s verify accepts that line with or without gh. The log keeps only changes
     (a hold back inside the restart wait is logged again), so its last line can be
     minutes old. The gate's live state is
     `~/.local/state/glaeda/cmux-runner/gate-<runner dir>.json` (`line`, the gate line for
     what it does now; `since`; `at`; `pid`), written when the line changes and every
     `GATE_STATE_EVERY_S` (30 s) besides; ci-dash's probe reads it first and falls back
     to the log's last line when `at` is old or `pid` gone (cmux22, 2026-11-15 20:32Z:
     the log said "the host is free; listening again" while a fleet build held host.lock).
   - **Failure is safe.**
     - A failed poll (a `ps` timeout under load) is logged and retried. After 5 in a
       row, the gate hands the runner back: it waits for the runner instead of killing
       it, and still ends it on a SIGTERM.
     - If the gate can't start (a broken hook or interpreter), `listen.sh` runs
       `run.sh` itself, as before the gate.
     - If the gate dies while its runner still runs, `listen.sh` never starts a second
       one. It stops the listener once it has no job, then exits 1 so launchd restarts
       a fresh gate.
     - A runner exit the gate didn't ask for passes through, so launchd's KeepAlive
       behaves as before.
   - **Hook updates.** When `--apply` replaces the hook, the gate re-executes the new
     hook in place and keeps its `run.sh`, so a gate fix reaches every mini without a
     runner restart. It does so only after the new hook accepts the exact argv it will
     get (`--parse-only`). SIGTERM and SIGINT stay blocked across the exec, so a stop
     is never lost.
   - **Busy runners.** An `--apply` that would change a loaded plist while the runner
     has a job fails that runner's agent step, "the runner has a job; nothing changed,
     re-run when idle", so it never boots out a running job.
   - **Draining.** A relabel (re-registration) or a retirement that finds the runner
     with a job writes `.glaeda-drain` in the runner directory (a reason and an expiry,
     one hour at most) and reports "draining". While it stands the gate takes no new
     job: the running job finishes, the listener is frozen at its Worker's exit and
     stopped, and stays off until the next `--apply` (the fleet retries a minute later)
     re-registers or retires it and removes the marker. A runner on a busy label used
     to take its next job seconds after each one ended, so the retries never saw it
     idle (glaeda#1825). Before a drain, a non-dedicated runner's planned hook writes
     land, so an older gate reloads one that reads the marker. Nothing on the mini runs
     that next `--apply`, so an apply's marker is bounded on the idle side too
     (`APPLY_DRAIN_IDLE_BOUND`): once the listener has stood stopped under it for
     `APPLY_DRAIN_IDLE_MAX_S` (10 min; `GLAEDA_APPLY_DRAIN_IDLE_MAX_S=0` turns it off),
     the gate moves it aside to `.glaeda-drain.waived`, logs `APPLY_DRAIN_STALE` and
     listens under the registration it has (cmux24, 2026-11-27: six dedicated runners
     held idle up to an hour behind a blind re-register no apply came back for). Hand
     drains and cmux-ci's lend drain are left to their writers.
   - job-started still refuses a job handed over in the moment before a stop.
   - **A drained host.** Every listener role honours `.glaeda-drain` (gui, session,
     nightly, fast and dedicated runners included). When every runner on a mini has a live
     marker, as a hand drain for a repair writes, the mini is drained as a whole
     (`HOST_DRAIN`): the build worker's `fits` advertises no ci-step (its `refusal`
     says why) and `admit` refuses, so no new ci-step takes `host.lock`. Markers the
     apply writes for a relabel or a retirement (`"by": "glaeda-cmux-runner --apply"`)
     never make a host drain, even on every runner. Fleet builds outside ci-steps
     (`with-host-lock`) do not read the marker; hold the mini's build worker with a
     controller reservation (`cmux-ci reserve --workers W --pool P`) for those.
5. Confirms through the GitHub API that the runner is listed with every label and
   waits up to 90 s for it to report online.

The receipt is `~/.local/state/glaeda/cmux-runner/receipt.json`. A second `--apply`
reports every step as unchanged. A plan with any blocked step applies nothing, and
a blocked `--apply` exits 1. One install per user: an `--apply` with a different
`--runner-dir`, `--name`, `--repo` or `--org` than the receipt is blocked until the
first one is uninstalled.

## 2b. No gh on the mini: pipe the token over SSH

Mint the one-time token on the operator's machine and pipe it in. It travels only
through the pipe: never an argv, a file, or the output on either side.

```bash
ssh MINI '~/glaeda/scripts/glaeda-cmux-runner --token-stdin'    # plan the gh-free path
gh api -X POST repos/manaflow-ai/cmux/actions/runners/registration-token --jq .token \
  | ssh MINI '~/glaeda/scripts/glaeda-cmux-runner --apply --token-stdin'
```

`glaeda-cmux-runner`, `glaeda-cmux-runner-hook` and `glaeda_reservation.py` must sit
side by side on the mini, plus `glaeda_fleet_labels.py` for `--manifest` (section 2c). Without `gh`, the release metadata comes from the public API through curl,
a name that is already registered is refused by `config.sh` itself, and step 5 is
confirmed from the runner's own log (`Listening for Jobs`) and `.runner` instead of
the API. Check the labels from the operator's machine (section 3).

Uninstall works the same way with a removal token:

```bash
gh api -X POST repos/manaflow-ai/cmux/actions/runners/remove-token --jq .token \
  | ssh MINI '~/glaeda/scripts/glaeda-cmux-runner --uninstall --apply --token-stdin'
```

If that removal fails there is no API fallback on the mini; delete it by id from
the operator's machine with `gh api -X DELETE repos/manaflow-ai/cmux/actions/runners/ID`.

## 2c. Labels come from the fleet manifest

For a fleet member, pass the manifest instead of `--labels` (the two are exclusive):

```bash
glaeda-cmux-runner --apply --token-stdin --manifest ~/glaeda-runner/mini-fleet.json --member cmux10s-mac-mini
```

The label rule lives in `scripts/glaeda_fleet_labels.py`, shared with
`glaeda-mini-fleet`, and must sit next to `glaeda-cmux-runner` on the mini. The
manifest is cmuxterm-hq `build-fleet/mini-fleet.json`; see that repository's
`build-fleet/FLEET-MEMBERSHIP.md`. The member's entry decides everything, and the
runner is named `<member>-glaeda` unless `--name` says otherwise:

| Manifest field | Label |
| --- | --- |
| always | `glaeda-mini` |
| `class`: `xl`, `std` or `light` | `glaeda-class-<class>` |
| `availability`: `dedicated` or `opportunistic` | `glaeda-<availability>` |
| each `defaults.xcode.apps` entry (with host `overrides`) that is really installed | `xcode-<version>` |
| the same, only for `dedicated` members | `glaeda-<class>-xcode-<version>` |
| the host's macOS major version (`sw_vers -productVersion`, 27.0.1 is 27) | `glaeda-macos-<major>` |

"Really installed" means the path is a real directory, not a symlink, and
`xcodebuild -version` under it prints exactly that `Build version`. The combined
`glaeda-<class>-xcode-<version>` label (for example `glaeda-std-xcode-26.6`) is the
one a pool picker routes a whole run to. Opportunistic members never carry it, so
they never receive a required job.

`runner.devCompile: true` on a dedicated std or xl member assigns its first existing
side instance (`instance == canonicalRoots`) to the DEV compile lane, the
freshness slot. That instance carries `glaeda-dev-std-xcode-<version>` without
ordinary pool, root, side, GUI, session, fast or iOS labels. An xl slot (an M5
Ultra Studio) carries `glaeda-dev-xl-xcode-<version>` and the std label too, so
the feed's Release compile queued on the std label reaches an idle Ultra as well
as an M4 Pro (an Ultra: 9.0 min against 16.4 min p50 on an M4 Pro, 2026-11-03).
No light member holds the slot. Only its hook passes
`--dev-compile-runner`; every other instance keeps its normal labels and hook.
A shape with no side instance is refused. This reuses an instance and adds no
runners, cores, compile slots or canonical roots. Its hook admits only cmux
NEXT's feed compiles from `cmux-next.yml` on `feat-cmux-next`:
`cmux-scheme-compile` on a push or a `dev_daily` dispatch, and on a push the
`release-compile` that gates the nightly-next promotion.

DEV and ordinary jobs share the capacity ledger, but while the slot is idle its
gate holds `capacity/fresh.reserve`, which keeps `FRESH_RESERVE_UNITS` (3, one
release-compile) from every other job and runner gate on the mini, like the gui
runner's one-unit reserve. PR jobs beside it drain off those units instead of
refilling them, so the slot keeps listening for the next feed compile; the slot
itself listens only with room for one. Before this, PR side jobs filled both
DEV minis and held the slot offline as full (2026-10-26 from 23:53Z), and a
promote compile queued 30+ minutes behind PR jobs. The reserve goes back once
the slot's job holds its units, and dies with the gate. cmux's placement
takes the slot only while it has an idle runner and otherwise uses the side
label and Blacksmith, so no job waits on the reservation. A DEV hook waiting
for capacity uses the existing `admit.want` fairness mechanism, then refuses
after 60 seconds so the workflow can use its normal fallback.

`runner.rootsTakeSide: true` on a dedicated member (no `trustedRef`) gives its
root runners (instances below `canonicalRoots`) the member's side labels as
well as their root labels, so an idle root runner takes a queued side-lane job
(work stealing; the per-host trial of cmuxterm-hq#6740). Nothing else changes:
the root listener gate still listens only with `ROOT_FIT_UNITS`, a
persistent-dd token and a canonical root free, the hook admits each job by its
own cost, nightly-first holds the mini's listeners while a nightly job waits,
and every other instance keeps its labels and hooks. Off by default.

`runner.nightlySlot: true` on a dedicated member (no `trustedRef`, no
`poolPrefix`) gives its next side instance after `canonicalRoots`, after the
freshness slot when `devCompile` is set too, the nightly pool label
`glaeda-nightly-<class>-xcode-<version>` in place of its side label, its own
`glaeda-runner-<name>` label (as a root runner has), so cmux's owned signing pick can pin
it, and its hook `--nightly-runner`. Like the freshness slot it reuses an instance and adds no
runners, cores or roots; its neighbors keep their labels and hooks. It admits
only nightly-tier jobs (the hook's `job_tier`: `nightly.yml` on `nightly-next`
or `main`, main's dispatch of `cmux-next-dev-daily.yml` (the DEV feed's sign,
verify and tip DMG), main's scheduled `nightly-next-canary.yml` and
`nightly-next-launch-smoke.yml` (the post-publication checks of a nightly build;
a dispatch of them keeps the ordinary tier), and the Release compile that gates
nightly-next's promotion). The canary and the smoke are `isolated` jobs (4 units, no
token) and wait at most `NIGHTLY_CAPACITY_WAIT_S` on any attempt, since a nightly
waiter holds every other gate on its mini; a refused one is re-run by cmux's
owned-pool rescue, and the re-run takes Blacksmith. The launch smoke's `pick`,
`record` and `crashed` jobs share its slot and build nothing, so they are `light`.
So are the canary's `pick`, `verdict` and `failed`, and any job of either
workflow that no table names: costed as a compile, the canary's `pick` was
refused on busy nightly minis from 2026-11-17 09:37Z and cancelled its runs.
The DEV daily's Mac jobs (`verify`, `tip-dmg-build`) are `light` (they work only
in `$RUNNER_TEMP`) and wait up to `NIGHTLY_CAPACITY_WAIT_S` on main's dispatch. GitHub
hands a queued job to the next idle runner in arrival order, so a nightly job
queued on a side label waited behind every PR job queued there first and never
reached a mini (2026-10-27). No PR job asks for the nightly label, and the slot's
gate listens however full the mini is (units, waiters and CPU saturation do not
hold it; disk, a fleet build's host claim, eligibility and heat still do), so
the nightly job is taken at once. Its job then waits first in line (FEED_FIRST):
no other admission takes a unit, every other runner's gate on the mini holds,
and it keeps no reserve. NEXT's app build on attempt 1 still waits at most
`NIGHTLY_CAPACITY_WAIT_S`, then is refused so its re-run takes Blacksmith.

cmux-next.yml's fast tier waits at most `FAST_TIER_CAPACITY_WAIT_S` (60 s) for units or
tokens, on any runner (FAST_TIER_WAIT), then is admitted busy with no unit beside the mini's
other jobs (FAST_TIER_BUSY, hq#17742) instead of refused. Its 20-minute timeout counts the
wait in "Set up runner", and a run after admission takes 866 s p50: of 191 fast tiers that
waited 60 s or more (2026-11-16 to 11-19), 3 passed, and 141 timeouts had spent 68202 s of
their caps waiting. A refusal's re-run went back to the same label and was refused again,
and nothing re-runs a PR job GitHub timed out.

Its generated files job waits at most `GENERATED_FILES_CAPACITY_WAIT_S` (240 s) the same way
(GENERATED_FILES_WAIT): its 70-minute timeout counts the wait too, and on 2026-11-22 03-05Z
eight ran it out mostly waiting (up to 69.9 of 70 minutes). Past the bound it is admitted
busy like the fast tier (FAST_TIER_BUSY), not refused.

An ordinary home-repo isolated job whose need fills the mini (its units, with the idle
reserve it must leave, are every unit there) waits at most `ISOLATED_CAPACITY_WAIT_S`
(600 s) for the mini to empty, then is refused so cmux's owned-pool rescue places it again
(ISOLATED_WAIT). A mini running PR work never empties: on 2026-11-22 generated-files waited
4160 s on a 7-unit mini ("N of 7 units free ... needs 7") until its run was cancelled, and 9
of 11 such jobs in 15:40-18:40Z were cancelled waiting. A smaller isolated job keeps its
unbounded wait. `GLAEDA_RUNNER_ISOLATED_WAIT_S` on a runner sets the bound; `off` or `0`
lifts it.

Right after nightly jobs in that line come stack-blocker jobs: a `manaflow-ai/cmux`
pull request job (same repository, not a fork) whose PR carries the `stack-blocker` label
in the job's own event payload (`GITHUB_EVENT_PATH`, no API call). They go ahead of DEV
compiles and every other PR or side job, by arrival among themselves, but unlike a nightly
job they hold no other admission, hold no gate and keep the idle reserves. A label added
after the run was created reaches the hook with the PR's next run.

Then come the feed builds (`TIER_DEV`): the DEV compiles, and the cmux-tui tree build of a
`feat-cmux-next` push (`cmux-tui-artifacts.yml`'s `build`, `FEED_TREE`), which the push's
nightly-next app waits 45 min at most to bundle. They go ahead of PR and branch jobs that have
waited under `FEED_JUMP_S` (20 min) and hold no other admission. That tree build is cmux's reusable
cmux-tui `build`: cargo in its workspace, so it is isolated (units, no token) under every
workflow that calls it (`TREE_BUILD_CALLERS`). The job table is keyed by the caller's file, so a
new caller must be listed there. Until it is, the job is an unknown job, a compile that waits for
persistent-dd and canonical root 1, and its log says so once before it waits: `<workflow> <job>
is in no job table of this hook`. On 2026-11-13 the tree build of a `feat-cmux-next` push waited
49 min for root 1 that way, behind a branch's tree build, and was cancelled by its 60 min timeout.

`glaeda-macos-<major>` is observed on the mini, not declared, so a fleet that straddles an
OS upgrade can route a job to one macOS (`runs-on: [glaeda-std-xcode-26.6, glaeda-macos-27]`).
It is never the bare `macos-<N>`: that is GitHub-hosted vocabulary, and cmux's workflows check
that a `macos-*` request landed on GitHub-hosted capacity. If `sw_vers` gives no usable answer,
the runner keeps the OS label it registered with. An upgrade changes the label: re-register
the runner with a `--manifest` apply, or `fleet runner relabel HOST --apply` from the operator Mac.

The installer refuses a member whose roles lack `ci-runner`, and refuses class `dev`
(takes no jobs) and `borrowed` (jobs only inside a VM, not through this tool).

GitHub fixes labels at registration, and changing them through the API needs an
admin token that a mini does not hold. So when the manifest's labels differ from
what the receipt registered, `--apply` with a registration token (`--token-stdin`,
or a logged-in admin `gh`) re-registers the same runner in place. It stops the
LaunchAgent, clears the local registration files (including the runner's
`_migrated` copies), runs
`config.sh --replace` under the same name, and starts the agent again. `_work` and
its hot state stay. It refuses while a job is running. If `config.sh` fails midway,
the runner stays stopped with the old registration still listed. Re-running with
a fresh token re-registers the same name with `--replace`; when `gh` is on the mini,
it refuses first if that name now belongs to a different runner id. A re-run that
passes neither `--labels` nor `--manifest` keeps the labels and name it registered
and never relabels. If `--replace` itself was interrupted after GitHub assigned the
new id, the id check blocks; pass `--replace` to take the name back.

**What `registration.labels` means** (hq#16433). It used to hold what some earlier
apply *asked* GitHub for, which only a successful relabel rewrote: once GitHub held a
newer set, every later pass read GitHub, found nothing to do (an `unchanged` register
writes a registration only when there is none) and left the receipt understating the
runner for good. The gate reads exactly these labels (`cap_labels`) and drops every
feed job whose labels they do not cover, so an understating receipt hides takeable
jobs. Now, whenever a plan read GitHub's own labels for this runner, `--apply` records
that reading - including when the relabel it wanted is blocked (the runner is mid-job)
or fails - and two fields say what the set is:

- `labelsSource`: `github` (read from GitHub for this runner), `registered` (what a
  register or relabel of ours just got), or `requested` (an adopted registration no
  reading covered: the manifest or hostname default, which can overstate it).
- `labelsObservedAt`: when that reading was taken, stamped on every confirming pass.

A reading is recorded only when the registration behind it is the one this receipt
made: `lookup_runner` finds a runner by name, so a name that now carries a different
id leaves the receipt alone and the plan says `githubLabelsIgnored`. Overstating is the
one direction a receipt must never drift - claiming a label GitHub does not hold has
the gate keep room for work this runner can never be handed.

The plan names every label drift on the register step: `label drift (receipt)` or
`label drift (GitHub)`, "registered labels differ from what this version would
register: +added -removed". A re-run without `--manifest` still reports GitHub drift,
and says to pass `--manifest` and `--member` to re-register.

**The root step runs itself through fleet-sudo.** On a host whose sudo asks for a
password, a gateway or small runner's `--apply` stages its daemon plist and fails with a
`ROOT STEP NEEDED` note (every sudo in the installer is `-n`; none needs a terminal).
`glaeda-cmux-runner-fleet --apply` then runs that step itself: one
`{ echo 'set -- USER K...'; cat scripts/glaeda-runner-daemon-root; } | fleet-sudo HOST -f -`
per member, naming every instance that asked (the root script rewrites one sudoers
drop-in, so two at once would race), from its own checkout. If that works, it re-applies
those instances. If it fails, or no fleet-sudo is on PATH, the instance keeps its failure
and the reason. `$GLAEDA_FLEET_SUDO` names the tool; `$GLAEDA_FLEET_NO_ROOT_STEP=1` leaves
the step to the operator.

**Never relabel from a stale copy.** A copy's labels come from its own code: the Sep 24
copy in cmux15's `~/glaeda-runner/scripts` planned "unchanged" because it predated the
`glaeda-runner-<name>` label. On a mini with an OTA release installed (`glaeda-update`),
a copy whose runner files differ from that release and are older (by its
`.glaeda-source.json` stamp, its release tag, or its git commit date; unknown counts as
older) fails the `scriptCopy` preflight: the plan is not ready, `--apply` is refused, the
note names the release's own copy to run, and the release's plan labels are shown as
`label drift (release ...)`. `--allow-stale` overrides. `glaeda-cmux-runner-fleet`
writes the stamp when it stages; `glaeda-update` refreshes an older staged copy from the
installed release on every run (every 10 minutes), and keeps a copy an operator staged on the release's day
or later unless the release descends from the stamp's commit.

Job completion also considers detached `cmux-ci-media-*` TUI and screen-detection
helpers in Xcode DerivedData. The generated app tag must match its DerivedData
tag. Cleanup holds the exclusive host lock, defers while another Runner.Worker
is live, and rechecks the complete command and process start identity before
each signal. It runs as the build user and handles at most 16 processes per
completed job; a busy host defers cleanup to a later completion.

**Hook fixes roll out without `--apply`.** Every `glaeda-update` run that installs or finds its
release current (every 10 minutes, its `APPLY_EVERY_S`, and within about a minute of a new release on its ring) also runs the installed release's `glaeda-cmux-runner --refresh-hooks --apply`. In each runner directory
a receipt owns, it writes `glaeda-hooks/glaeda-cmux-runner-hook` and
`glaeda_reservation.py` atomically and synced (0755 and 0644, the module first) and nothing
else, so no registration token or org-admin access is needed. It replaces only a file whose
bytes are a version the release descends from (the release's `hook-history.json`); a hook
installed from a newer main, or edited, is `kept`. A runner with a `Runner.Worker` (or
where pgrep cannot tell) is watched for up to 4 minutes (`REFRESH_GAP_WAIT_S`) and swapped
in the first gap between two jobs, checked again right before the swap. One still busy after
that is `deferred`, and the checked new files are staged beside the old ones
(`.glaeda-cmux-runner-hook.next`, `.glaeda_reservation.py.next` and `.hook-next.json`, which
names the hook they replace): that job's own job-completed installs them as its last step, so
the next job-started runs the new file whole and the gate reloads it. A stage that would replace
another hook (an `--apply` wrote one since) is dropped. (One look per run left runners that ran
jobs back to back on a hook two releases old for hours, and such a runner's old gate still runs
in the gaps between its jobs.) While it waits, the refresh holds the runner lock, so an
`--apply` can wait up to 4 minutes. The new hook is staged in `glaeda-hooks/` and must `--parse-only` every hook call in
the installed wrappers (job-started, job-completed, listen, take-root, take-gui) under the
wrapper's own interpreter, or the runner is `blocked`, since a rejected job-started would
fail every job. `--apply`, `--uninstall` and `--refresh-hooks` share one lock
(`~/.local/state/glaeda/cmux-runner/runner.lock`); a refresh that finds it held waits for
the next run. The listener
gate notices the new file and re-execs it, adopting its running `run.sh` ("the hook
changed; reloading the gate"). Wrapper, label or LaunchAgent changes still need
`--apply`. From an operator Mac, cmuxterm-hq's `fleet runner relabel HOST` stages glaeda's
`origin/main` in a temporary directory and does the whole relabel.

**Which runners lag main.** `scripts/glaeda-runner-hook-lag` (read-only, from a worktree at
`origin/main`, with SSH to the members) loads every runner's installed hook on its mini and
compares its gate settings with main's: each module-level value that reads a `GLAEDA_RUNNER_*`
variable with a code default (`GATE_FIRST_POLL_S`, `GATE_RESTART_FREE_S`, `GATE_CPU_PAUSE`, ...).
No runner sets those variables, so a hook that lags main runs main's old defaults. A runner
`lags` when a setting differs or is missing, `differs` when only its bytes do. A lagging runner
is `converging` when it has exactly the settings of the hook before main's last hook change
and that change is still on its way (docs/GLAEDA_OTA.md step 3): not yet on stable and younger
than the soak, a silent canary's wait, promote.yml's hourly schedule and two glaeda-update runs,
or on stable for less than those two runs. A runner further behind lags. It asks only the
members that leo-workspace `machines/fleet-registry.json` names as machines agents may ssh to:
a `no_touch` machine or one whose approval policy says never ssh (the AWS Macs), or one the
registry does not name, is skipped without any probe. Exit 1 when one lags or a member cannot
be read. It only reports: the heal is the refresh above or `--apply`.

Relabelling keeps the runner's name. Moving an existing `<hostname>-glaeda` runner
to a member whose name `<member>-glaeda` differs is a different install: the
command refuses it as a conflict until `--uninstall --apply` removes the old one,
or pass `--name` with the existing name to relabel it in place.

## 2d. Several runners per mini

A manifest class carries a runner count and the capacity units they share
(defaults: `std` 4 runners and 14 units, `light` 2 and 10, `xl` 8 and 22; units are
cores, so a class's units are its machines' core count). Override
them with `defaults.runner.classes.<class>` `{"runners": N, "capacityUnits": U,
"compileSlots": C}`, or per host under `overrides.runner.classes.<class>`. A
dedicated pool can set `runner.poolPrefix` to a lowercase prefix such as
`aws-`; its pool, root, side, and GUI labels then become
`glaeda-aws-std-xcode-26.3`, `glaeda-aws-root-std-xcode-26.3`, and their
corresponding role labels. Keep that namespace in the CI pool allowlist so
ordinary `glaeda-std-*` jobs cannot select it accidentally.
`compileSlots` (default 1, at most U/5, a compile's 5 cores) is how many compiles run at once, one
`persistent-dd` token each (`persistent-dd.token`, `persistent-dd-1.token`, ...).
Raise it only once cmux's compile admission keeps its canonical root and kept
state per runner; with shared paths two compiles would clobber each other. Re-apply
every instance on the mini together: runners that disagree on the count run as many
compiles as the highest one allows. Each runner is one
`--instance K`. From an operator machine (gh as a repo admin, SSH to every member),
one command brings the whole fleet to the manifest, every member and every instance
at once:

    scripts/glaeda-cmux-runner-fleet                 # plan: the gate on every member, read-only
    scripts/glaeda-cmux-runner-fleet --apply --org manaflow-ai --group glaeda-minis --hosts cmux12s-mac-mini
    scripts/glaeda-cmux-runner-fleet --apply --org manaflow-ai --group glaeda-minis   # every instance

Run it from a worktree at origin's `main`. Before anything is staged, the run reads origin's
`main` with `git ls-remote` (nothing is fetched; an old checkout's own stale `origin/main`
ref cannot vouch for it) and every target member's `~/glaeda-runner/scripts/.glaeda-source.json`
over SSH. `--apply` refuses, changing nothing on any member, when HEAD is not origin's `main`
(or either cannot be read), or when a member's stamped commit is not an ancestor of HEAD: a
downgrade from an old checkout, or a deploy from a branch HEAD does not contain. It also
refuses when `git status` shows uncommitted changes to the staged files or to the fleet tool
itself, or when any of them is marked `--assume-unchanged` or `--skip-worktree` (edits git
status cannot see), since the stamp names HEAD. The refusal names the member, its stamped commit and HEAD. A member with no stamp, or one
that cannot be read, is not a downgrade, and the output says so. The plan lists the same
findings and exits 0. `--allow-downgrade "REASON"` overrides every refusal for a deliberate
rollback or branch canary; control characters are dropped from the reason, which is printed and
recorded in every staged stamp as `allowDowngrade` (`reason`, and the refusals it overrode for
that member). A PR canary deployed that way and then squash-merged is never an ancestor of main,
and its commit may not exist locally; a stamp carrying `allowDowngrade` therefore does not refuse
a run whose HEAD is origin's `main`, which reports "rolling forward from a deliberate off-main
deploy (reason: ...)". That is by design even while the canary's PR is still open and unmerged:
a run from main replaces the canary, so re-stage it afterwards if it should keep running. The
stamp names the HEAD the guard checked, never an untracked stamp or `release.json` beside the
scripts; if the commit's stamp cannot be built, none is written. Running from an OTA release copy, which has no git checkout,
needs `--allow-downgrade`. A shallow checkout fails closed: an older stamp beyond its history
reads as not an ancestor, so fetch the full history (`git fetch --unshallow`). A merge reaches
the fleet without this command: `glaeda-update` brings every runner mini's staged copy and hook
files to the installed release every 10 minutes ("Hook fixes roll out without `--apply`" above,
and `docs/GLAEDA_OTA.md`). Run `--apply` for what that does not cover: new runners, labels,
capacity, or a deliberate canary or rollback.

The fleet is registered at org scope (section 2e2), so an apply names that scope. Without
`--org`, the apply asks for the repository scope, finds each runner's org-scope receipt, and refuses
every instance ("this Mac already has a runner install ... on manaflow-ai") before changing
anything.

It runs each member's job-started gate read-only first and skips members that are
not eligible yet, so a mini joins the pools on the first run after it is onboarded.
One registration token per instance is minted locally and piped over SSH. By hand,
for one member, the same thing is:

    for k in 0 1 2 3; do
      gh api -X POST repos/manaflow-ai/cmux/actions/runners/registration-token --jq .token |
        ssh MINI "~/glaeda-runner/scripts/glaeda-cmux-runner --apply --token-stdin \
          --manifest ~/glaeda-runner/mini-fleet.json --member MEMBER --instance $k"
    done

Instance 0 keeps the original paths. Instance K gets `~/actions-runner-glaeda-K`,
the LaunchAgent `com.teamleaderleo.glaeda.cmux-runner.K`, its log
`~/Library/Logs/glaeda-cmux-runner-K.log`, its receipt under
`~/.local/state/glaeda/cmux-runner/instance-K/` and the name `<member>-glaeda-K`,
with the same labels, so the pool grows by K runners. An instance past the class's
count is refused. Every instance bakes the same `--capacity-units`, so the mini
never runs more than its units, however many runners pick up jobs. Uninstall one
with `--uninstall --apply --instance K`.

### Capacity arithmetic: measured needs against measured hosts

Leo, 2026-11-15: "And I don't mean, you know, some weird blanket like let's put this on this type of machine, that
on that type of machine. I mean so in the sense of like this has this many CPUs." So admission is one rule on every
host (the hook's CAPACITY_ARITHMETIC): a job is admitted while the cores of the jobs it already admitted plus this
job's need fit the host's cores, and their RAM plus this job's fits the host's RAM less a floor.

- A job's need: `scripts/glaeda-job-needs.json` (schema `glaeda-job-needs/v1`, generated in cmuxterm-hq
  `build-fleet/data/job-needs.json` from the jobs the hook logs). Cores are `ceil(cores_p90)` of the job's own row,
  else its `JOB_CORES` entry, else its class's row, else `CLASS_COST` (at least 1; the 0-unit token classes, fast and
  gateway, stay 0; a signing job still takes the whole host). RAM is `rss_peak_mib_p90` (resident) of the job's
  row, else its `mem_peak_mib_p90` (the footprint, which counts compressed and swapped pages and can exceed the
  host's RAM), else its class's row, else none. A row's `by_ncpu` entry for the host's `hw.ncpu` comes before the
  pooled row, since jobs expand to the cores they find. Rows (and `by_ncpu` entries) under `min_samples` are
  skipped. A missing, malformed or stale (30 days) file gives today's tables exactly. Rows are keyed by workflow
  file, and each job record the hook logs carries the same `workflow_file` admission keys by.
- It ships like the hook's other runner files: `glaeda-cmux-runner-fleet` stages it into `~/glaeda-runner/scripts`
  and `glaeda-update` keeps that copy at the installed release's, and the hook reads it from there. To update it,
  copy hq's file over `scripts/glaeda-job-needs.json`, check it with
  `scripts/glaeda-cmux-runner-hook needs --needs-file scripts/glaeda-job-needs.json` (exit 1 when it would fall
  back), and merge.
- A host's capacity is read on the host: cores from `hw.ncpu` less `--reserve-cores` (the manifest's
  `runner.classes.<class>.reserveCores`, for cores kept for work outside the ledger), RAM from `hw.memsize` less a
  floor of a tenth of it (at least 1 GiB; an eighth, at least 4 GiB, until 2026-11-19), in 1 GiB `mem-N` flock files beside the `unit-N` ones.
  `--capacity-units` still turns the ledger on and is the count only where the host cannot be measured. Every
  caller of the same ledger passes the same `--reserve-cores` (the build worker's `fits` and `admit` too;
  `glaeda-promotion-admit` reads it from the runner's `job-started.sh`). A hook older than this change rejects the
  flag, so rolling a member that has `reserveCores` back below it needs a re-apply from that older checkout.
  `GLAEDA_RUNNER_RAM_LEDGER=0` in the runner's environment turns RAM accounting off. The memory-pressure gate and
  the disk floor stay.
- Held units follow live use (the hook's LIVE_UNITS; Leo, 2026-11-17: "maximizing the amount of time that we're
  using our stuff"). A job is admitted at its estimate and keeps it for its first 2 min (`DYNAMIC_WARMUP_S`, 7 for
  compile-gui). Then its sampler takes the peak of its tree's cores over the last 2 min (`DYNAMIC_WINDOW_S`, at
  least 1 min of samples, else it keeps what it holds), and its holder lets every unit above
  `ceil(peak * 1.25)` (at least 1) go at once, so the next admission and every idle listener's gate see them free.
  A daemon-test admitted at 6 units that runs at 1 core keeps 2. Units only shrink: a job that bursts back above
  them shares the cores (slower, never failed), and the gate's CPU mark holds new work while the host is busy. No
  release while host CPU is at 95% or more, under memory pressure, thermally limited, or with many processes in
  uninterruptible wait (the job record's contended threshold). Signing jobs and a reserving runner's own job keep
  their admission. RAM chunks are never released early: the floor and the memory-pressure gate stay.
- A job whose RAM need is more than the host's RAM capacity takes all of it, so it runs only when the host is
  otherwise RAM-idle; it is never refused for RAM. A job waiting for RAM waits as for units (its marker wants
  `units`), so FEED_FIRST, the nightly slot and the signing drain are unchanged.
- The listener gate holds a runner while the RAM its costliest job needs (that fits the host at all) is taken, as it
  does for cores.
- HEAD_FIT: a plain side runner listens with room for the head of its queue (the oldest queued job it could take, in
  the build controller's workflow_job feed) when that job's own need is larger than the side fit. GitHub hands that
  job first, and a job that waits for units in "Set up runner" spends its timeout-minutes there (cmux#44505's
  generated files, 2026-11-17: 19 min waiting for 8 units, then cancelled at 40 min). Every job of a cmux-next workflow that the hook's job tables name (`head_job_key`, read from its display
  name, so "macOS fast tier" counts) counts; an unknown name, a stale or unreadable feed, or no queued job keeps the side fit.
- `scripts/glaeda-cmux-runner-hook needs` prints what a host's admission reads (cores, RAM, floor, each class's need).
- Listeners: a member's plan summary carries `listeners`, `glaeda_fleet_labels.listener_count()`: as many runners as
  the host could run of the smallest common job (1 core, 1 GiB) by cores and by RAM over the floor, at most
  `MAX_RUNNERS` (14 on an M4 Pro, 12 on an M6, 10 on an M4, 16 on an Ultra). Declare that as the class's `runners`
  so the arithmetic, not the runner count, decides how many jobs run.
- Every default-namespace PR pool member's plain side runners also carry the classless
  `glaeda-side-xcode-<version>` (`shared_side_label`): a workflow that routes there is placed by fit. The class side
  labels stay for the workflows that route to them.

### Each admitted job compiles with its share of the cores

Units cap how many jobs a mini runs, not how many threads each starts: before this, every admitted job's
swift-frontend, rustc, make and git started one thread per core, and the 14-core minis ran at load 40 to 208
(2026-11-05). So `job-started` writes the job's share to `$GITHUB_ENV`: cores times its units over the mini's
units (units are cores, so a std mini's compile gets 5), at least 2. It sets `CMUX_CI_CPU_BUDGET` (cmux's own
scripts size swift build and test `--jobs`, Swift Testing suites and webview test files to it),
`CARGO_BUILD_JOBS`, `CMAKE_BUILD_PARALLEL_LEVEL`, `MAKEFLAGS=-jN` and git's `pack.threads` (through
`GIT_CONFIG_COUNT`/`KEY_0`/`VALUE_0`, only when the runner sets no `GIT_CONFIG_COUNT`). A variable the runner's
environment already sets is left alone, and a step's own `env:` or inline value wins over `$GITHUB_ENV`. A job
holding the whole mini (exclusive) or no shared unit (fast, gateway) gets no cap. The job log's admitted line says
`compiles with N cores`. `GLAEDA_JOB_SHARE=0` in the runner LaunchAgent environment turns it off without a
redeploy. A ci-step `admit` reports the same share as `cpu`, the build worker's grant for the step.

### Build worker steps on the same ledger (cmuxterm-hq#794)

The build worker can run CI steps (cmuxterm-hq `ci-step` jobs) beside the runners' jobs, admitted by the
same `take_capacity`, so a mini claims a step only when it fits:

    glaeda-cmux-runner-hook fits    --capacity-units U
    glaeda-cmux-runner-hook admit   --class light --job-key KEY --watch-pid WORKER_PID --capacity-units U
    glaeda-cmux-runner-hook release --job-key KEY

Pass the `--capacity-units` (and `--compile-slots`, `--canonical-roots`) the runners' hooks bake, and the
worker's `--host-lock`, `--reservation` and `--capacity-dir`, so both scan one ledger (on the minis the worker
runs as `cmux` with root `/Users/Shared/cmux-build-fleet`, the runners' `FLEET_DIR`). `fits` prints the step
classes (`light`, `isolated`) the mini could admit now, from the listener gate's probe, and none while a fleet
build holds or waits for the host lock. `admit` takes the class's units without waiting and leaves them with a
holder that watches the worker's pid, or exits 1 with the capacity reason; a key admits once. The holder files
are named by a digest of the key, so one key's `release` never touches another's. Each prints one JSON line.
A runner job waiting for units (`admit.want`, which names its need) holds off a step only where the step would take
its turn (`STEP_BACKFILL`): when its need fits in what is free now, the step fits only beside it; when it does not,
the step may take the free units it cannot use, until the job has waited `STEP_BACKFILL_S` (10 min,
`GLAEDA_RUNNER_STEP_BACKFILL_S`), after which no step takes a unit until it is admitted. A nightly or signing
waiter, or a marker without a need, holds every step as before.
A dev build's exclusive host lock and a step's shared one exclude each other, as with runner jobs. Steps take no
root, persistent-dd, gui or simulator token yet: the worker is a system LaunchDaemon outside the console
session, and root classes move behind `admit` with compile placement.

## 2e. Trusted-only runners on a mini that holds a secret

A mini that holds a secret, such as the fleet-cas signing key on the writer mini, must never run PR
code as the user that can read it. Set the host's runner overrides in the manifest:

```json
"cmux7s-mac-mini": {"class": "std", "availability": "dedicated", "roles": ["ci-runner"],
                    "overrides": {"runner": {"trustedRef": "refs/heads/main", "trustedRepo": "manaflow-ai/cmux"}}}
```

Its runners then:

- carry `glaeda-trusted` and the pool label `glaeda-trusted-<class>-xcode-<version>` instead of
  `glaeda-<class>-xcode-<version>`, so a PR run's picker never counts or routes to them;
- bake `--trusted-ref refs/heads/main --trusted-repo manaflow-ai/cmux` into the job-started hook. It
  refuses (`refused: untrusted: ...`) every job that is not a push or schedule of exactly that repository
  on that ref: `GITHUB_REPOSITORY` and the payload's repository, `GITHUB_REF`, a push payload's `ref`
  and a schedule's default branch must all match, and a payload with `pull_request`, `workflow_run` or
  `merge_group` is refused. The hook lives on the host, so this holds even when a PR's workflow names
  the trusted label, and the exact repository keeps another repository in the org off the runner.

workflow_dispatch is refused: a dispatched workflow on main can check out any ref from its inputs (cmux's
app-host-test-rerun takes `refs/pull/N/merge`). pull_request, merge_group and workflow_run are refused too.

One exception, `HQ_MAIN_DISPATCH` (2026-11-21): a runner trusted for `manaflow-ai/cmuxterm-hq` on `refs/heads/main`
(cmux24's hq-fleet-route, hq-census, hq-report and hq-runner-maker; cmux17's and cmux22's hq-two-mac) also takes a
`workflow_dispatch` of that repository when `GITHUB_REF`, the payload's `ref` and the `GITHUB_WORKFLOW_REF` branch are
all `refs/heads/main` and the workflow file is one of HQ's that route there (`HQ_DISPATCH_WORKFLOWS`:
`fleet-reconciler-*`, fleet-selfheal, freestyle-runners, freestyle-loop, freestyle-pool, freestyle-template-store,
next-dogfood, synthetic-probes, synthetic-probes-environments-production, screen-share-zero-touch-probe,
new-tab-startup-probe, cloud-click-canary, ios-cold-launch-probe, ios-read-first-probe, screen-share-viewer-only-probe
and app-chat-fault-production; not a workflow whose `runs-on` is a dispatch input). Such a run executes main's own workflow at main's head, and
only someone with write access can start it, the same trust as a push to main; HQ's workflows routed to these runners
take PR numbers and phases as inputs, never a ref to run. A dispatch of another ref or repository, and pull_request,
merge_group and workflow_run (as events or payload keys), stay refused, and cmux's trusted runners refuse every
dispatch as before. HQ sends a dispatch here only while `vars.HQ_OWNED_DISPATCH` is `live`.

A second exception, `IOS_INTERNAL_DISPATCH` (2026-11-29, cmuxterm-hq#41540): a runner trusted for `manaflow-ai/cmux`
on `refs/heads/rc/cnx-ios-builder` (ultra2's ios-internal runner, in its own account `cmuxci-gui-01`) takes a
`workflow_dispatch` of that branch when the workflow file is that branch's own `ios-internal-nightly.yml` and the job is
`archive`. That workflow has no other trigger. The archive builds `inputs.sha`, so that input must be 40 lowercase hex,
and the hook then reads GitHub's public compare (`sha...feat-cmux-next`): it admits only a commit already on
feat-cmux-next and refuses when the read fails. A dispatch of another job, workflow, ref or repository stays refused, and
cmux's main-trusted runners refuse every dispatch as before.

`runner.trustedNextNightly: true` is a separate, default-off trust decision for cmux's NEXT nightly.
It requires a dedicated `manaflow-ai/cmux` trusted main runner with no `dev-builds` role, adds
`--trusted-next-nightly` to its host hook, and adds the `glaeda-trusted-next-nightly` capability label.
That label makes the owner relabel plan regenerate the wrapper; OTA hook refresh alone does not
change wrapper arguments. NEXT routing must require that label as well as the trusted pool and exact
runner labels. The only additional admission is a push whose environment
and payload both name `refs/heads/nightly-next`, whose `GITHUB_WORKFLOW_REF` is exactly
`manaflow-ai/cmux/.github/workflows/nightly.yml@refs/heads/nightly-next`, whose job is
`build-nightly-app`, and whose run attempt is `1`. Repository and hostile-payload checks still apply.
Schedules execute the default branch; NEXT promotion reaches this route through the nightly-next
push. Other NEXT jobs, refs, workflows, dispatches and re-runs remain refused. This does not add a
PR pool label, signing capability, or permission to restore PR-produced caches or publish shared
seeds. Keep local NEXT DerivedData and cache lineage separate from main. The cmux workflow must
retain its ephemeral overflow/rescue path until the merged hook and host eligibility are verified.

`runner.trustedNextSigning: true` (TRUSTED_NEXT_SIGNING; Leo, 2026-11-04: "reserve cmux15") is the same kind of
default-off trust decision, with the same requirements (a dedicated `manaflow-ai/cmux` trusted main runner with no
`dev-builds`). It adds `--trusted-next-signing` to the host hook and the `glaeda-trusted-next-signing` label, and
admits, besides main's own jobs, nightly.yml's signing and publishing jobs (the hook's `SIGNING_JOBS` of nightly.yml)
on the exact nightly-next push, on any attempt. Such a job takes the exclusive class on the member's pool like on any
mini (every unit and token, then no process of an earlier job in any runner's `_work`), holds every other admission
there while it waits, and waits `SIGNING_DRAIN_WAIT_S` at most, like a nightly-slot signing job. Its dedicated runners
declare `yieldToExclusive` (section 2e1) so they start nothing while it waits or signs. The hook's bytes change, so
a branch that carries `scripts/ci/glaeda-signing-hooks.txt` (cmux main) must list the new sha256 before the OTA: the
runner refresh keeps the old hook on a signing runner while an active run's commit, or a signing branch's tip, lists
the old hook and not the new one (`SIGN_HOLD`). A commit with no list holds nothing: nightly-next has had none since
2026-11-12 (cmux#41694), and its claim gate reads none. Only a 404 for the list from a commit that serves
`nightly.yml` counts as "no list"; any other failed read keeps the old hook, as before.

ONE_MINI_NIGHTLY (Lawrence, 2026-11-05: every classic and nightly-next nightly job on one Mac mini, cmux15, with no
Blacksmith) widens that runner, and only that runner, in three exact ways:

- a `workflow_dispatch` of the exact `nightly.yml@refs/heads/nightly-next` is admitted for its `SIGNING_JOBS` like
  its push (payload ref, repository and hostile-payload checks still apply), since cmux's one-mini mode routes a
  dispatched run's signing jobs here too;
- main's classic `nightly.yml` signing and publishing jobs (`CLASSIC_SIGNING_JOBS`: `build-sign-notarize-nightly`,
  `verify-signed-nightly`, `publish-nightly`, `generate-nightly-deltas`, `republish-nightly-deltas`, and main's
  nightly-next promotion jobs `promote-nightly-next`, `promote-nightly-next-acked`, `await-release-surface-ack`) are
  admitted on a `workflow_dispatch` of the exact `nightly.yml@refs/heads/main` (main's push and schedule jobs were
  already admitted). `verify-signed-nightly` and `await-release-surface-ack` hold no key and are light; the others are
  exclusive. Every other dispatch, workflow, ref, fork and pull request stays refused, and a trusted runner without
  `--trusted-next-signing` still refuses every dispatch;
- nightly-next's short key-holding jobs (`promote-nightly-next-acked`, `keep-published-dsyms`,
  `sentry-dsyms-nightly`, `sign-release-notes`, `publish-release-notes`, `publish-nightly-reel`,
  `publish-nightly-identity-legacy`, `republish-nightly-deltas`, `legacy-identity-target`) are `SIGNING_JOBS`: the
  exclusive class, so each one drains the mini once.

ONE_JOB_NIGHTLY (Leo, 2026-11-12, on the nightly's speed: "we need to start freaking enforcing, like, the speed";
cmux#42267) adds one `SIGNING_JOBS` entry, `nightly-next-one`: nightly-next's job that builds, signs, notarizes and
publishes in one job on this runner, admitted on the same exact `nightly.yml@refs/heads/nightly-next` push or
dispatch as the others. It holds the Developer ID key for its whole run, so it is exclusive from its first step,
build included: one claim and one drain per nightly, where the two-run pipeline drained the mini once per signing
job. No other runner class admits it, and main's `nightly.yml` has no such job (a dispatch of it stays refused).

NIGHTLY_DELTA_ADMISSION (cmux#57000) admits `nightly-next-deltas`, the post-feed delta job, on that same exact
nightly-next workflow and signing runner. Splitting work from a signing job must carry its admission and exclusive
capacity class with it: this job still holds the nightly signing key. Detectors in `scripts/test-glaeda-cmux-runner.py`:
`test_nightly_next_deltas_requires_exact_signing_provenance` covers push, dispatch, re-runs and refused provenance;
`test_nightly_next_deltas_holds_the_whole_mini_before_credentials` checks draining, the exclusive claim and exclusion
of concurrent jobs. Merge and deploy this admission before enabling the companion workflow job.

AUTO_RESUME (the same goal) admits main's `auto-resume-nightly-notarization.yml`, the classic continuation of a nightly
whose Apple notarization outlived the run, on its `workflow_run` and its `workflow_dispatch`. Both must be main's own
copy (`GITHUB_WORKFLOW_REF` `...@refs/heads/main`, `GITHUB_REF` main, a dispatch payload ref of main); a
`workflow_run` must name exactly `manaflow-ai/cmux`'s `.github/workflows/nightly.yml` run on `main` (head and base
repository `manaflow-ai/cmux`, source event push, schedule or dispatch, no pull request), with action `completed` and
main as the default branch (`auto_resume_refusal`). Every job of that workflow checks out `refs/heads/main` and reads
only the source run's artifacts, which `preflight` checks through the API first. The jobs that do the nightly's
work rank as nightly (`job_tier`); its three Apple-queue poll jobs rank no tier and are refused on every runner
class (below).

- On a `--trusted-next-signing` runner, and only there, the jobs that hold a release key (Apple certificate,
  notary API key, Sparkle key, R2 key or the release app key) *and* do work with it: `AUTO_RESUME_SIGNING_JOBS`,
  which `trusted_refusal` admits and nothing else. Holding a key is not the test; what the job does with it is.
  - `wait-and-staple`, `staple-outer`, `staple-stapled`, `publish`, `generate-deltas`, `republish-deltas`
    (`AUTO_RESUME_SIGNING_JOBS`): they staple, sign or publish, so each is a `SIGNING_JOBS` entry, exclusive
    class, one drain of the mini.
- `poll`, `poll-outer` and `poll-stapled` (`AUTO_RESUME_HOSTED_JOBS`) keep their hosted route in cmux, and no
  glaeda runner class takes one. `hosted_route_refusal` refuses them on the common path, before any class check,
  so the general pool is covered too, not only the classes that check trust (`trusted_refusal` on a
  `--trusted-next-signing` runner, `glaeda-nightly-only-admit` on a nightly-only one, both of which also refuse
  them). `job_tier` gives them no tier, so they cannot outrank a PR job, and their `light` class keeps the cost
  at 2 units and no root. Belt and braces on purpose: cmux routes all three to ubuntu today, and if that ever
  changed by accident the job is refused and requeued rather than parking a runner for hours.
  They hold the notary key, but each only asks Apple whether a submission is done, so its timeout is Apple's
  queue rather than work: 90, 360 and 360 minutes. No class puts them on the one nightly runner without stopping
  the nightly.
  - Exclusive, the claim holds the whole mini for that long. The exclusive class bounds how long a job *waits*
    for the mini (`SIGNING_DRAIN_WAIT_S`), never how long it then holds it, and every `yieldToExclusive`
    dedicated runner there starts nothing while a claim is held (`YIELD_TO_EXCLUSIVE`, bound 3 h, then it
    refuses its own job), so the nightly, classic and NEXT, stops.
  - Light, the claim is gone but the job's processes are not: an exclusive job needs no process of another job
    in any runner's `_work` before it may hold the mini (`stray_job_processes`), so a 6 hour poll means every
    nightly signing job behind it waits `SIGNING_DRAIN_WAIT_S` and is then refused so the run's Blacksmith job
    signs.

  Either way the mini sends signing to Blacksmith for hours, which is what the one-mini nightly exists to end,
  and the 30 minute feed freshness bound cannot hold. cmux's workflow put these three on ubuntu for this reason
  ("Apple queue latency never reserves signing workers"). Taking them off Blacksmith too needs the waiting split
  from the acting on the cmux side, so the mini is claimed for the stapling and not for Apple's queue. cmux
  gives the claim gate to the exclusive six, not to these three.

  The same reasoning is only partly discharged for the six. `wait-and-staple` (job timeout 180 min, an inner
  `notarytool` wait of 150) and `staple-outer` (150, inner 120) are exclusive and also wait on Apple inside the
  job, so one can hold the mini for hours, against `YIELD_TO_EXCLUSIVE_WAIT_S`'s 3 h. They stay exclusive
  because they do staple with a key, and the fix is the same cmux-side split; until it lands, a classic
  notarization that outlives its run is a multi-hour stall mode for the one-mini nightly. `publish` and
  `republish-deltas` are exclusive too and cmux runs them on ubuntu today, so like the three above they only
  reach this runner once cmux reroutes them, and `publish` has no `timeout-minutes` at all (GitHub's 360
  default), which it needs before it is routed here.

- A run's `pull_requests` is deliberately not read. It is every pull request whose head is that run's commit, in
  any repository, so a push run on main lists each fork's open main-to-main sync pull request (cmux's
  `nightly.yml` run 37603581609 listed four) and a contributor's open pull request into our main lists too.
  Reading it as "this was a pull request run" refuses every real run, and narrowing it is not sound either: an
  entry's url names its base repository, so our own main is the base of a contributor's, while `head.repo` is
  ours for a fork's sync one (`PullRequestMinimal` carries `id`, `name` and `url` per side, never `full_name`).
  It would buy nothing: the run's `event` is already `push`, `schedule` or `workflow_dispatch`, which excludes a
  pull_request run, and its `head_branch`, both repositories and this payload's own `pull_request` and
  `merge_group` keys are checked.
- On the nightly-only runners (`glaeda-nightly-only-admit`): `preflight` and `verify-stapled`
  (`AUTO_RESUME_LIGHT_JOBS`), light; they hold no key.
- The ubuntu jobs run on a mini's `/bin/bash` 3.2: `poll-outer`, `poll-stapled` and `publish` since cmux #36561
  (main `7badd980`).

A `workflow_run` from nightly-next, `rc/**`, a feature branch, a pull request or another repository, and a dispatch
of another branch's copy, stay refused, and a trusted runner without `--trusted-next-signing` still refuses every
`workflow_run` and dispatch.

What the gate cannot see, and the operator must keep true:

- The trust boundary is whoever can push to main: main's ruleset must block direct pushes, with no
  bypass list, so every commit there is a reviewed merge.
- Enabling `trustedNextNightly` additionally trusts whoever can update nightly-next and its promoted
  source. Protect that promotion boundary before activation; the hook does not prove branch protection.
- Trusted jobs must pin every action and reusable workflow by commit SHA, and must restore only caches
  that trusted runs wrote. A cache namespace that PR runs also write (build seeds, sccache, SwiftPM
  manifest caches) brings PR-produced bytes next to the secret.
- Also limit the org runner group to the one repository (an admin setting).
## 2e1. Dedicated runners: a builder's one job shape, managed like an instance

A builder that takes one job shape (cmux's nightly-next app build, the iOS internal archive) used to run as a hand-made
runner with its own LaunchAgent, outside every glaeda reconciler: no `.path` repair, no Rust toolchain hold, no OTA hook
refresh, no mini-health heal. It is now a manifest entry, and glaeda installs it like any instance:

```json
"overrides": {"runner": {"dedicated": [{
  "name": "nightly-next", "repo": "manaflow-ai/cmux",
  "labels": ["glaeda-trusted-next-nightly", "glaeda-trusted-light-xcode-26.6", "glaeda-runner-<old name>"],
  "admit": ["/usr/bin/python3", "~/nightly-builder/nightly_builder.py", "admit"],
  "watch": ["/usr/bin/python3", "~/nightly-builder/nightly_builder.py", "watch", "--loop"],
  "env": {"NIGHTLY_BUILDER_RUNNER_DIR": "{runnerDir}", "PATH": "~/.local/bin"}}]}}
```

`glaeda-cmux-runner --manifest M --member NAME --dedicated nightly-next --apply` installs it, and
`glaeda-cmux-runner-fleet --apply` applies every member's entries after its instances, each with a token for the
entry's own scope (an org migration never moves them). The install is `~/actions-runner-glaeda-nightly-next`,
LaunchAgent `com.teamleaderleo.glaeda.cmux-runner.dedicated.nightly-next`, receipt `instance-dedicated-nightly-next/`
(so `--refresh-hooks` reaches it) and runner name `<member>-glaeda-nightly-next`.

- **Exactly its labels.** It registers with `--no-default-labels` and only the listed labels: no `self-hosted`,
  `macOS`, `glaeda-mini` or pool label (`dedicated_runners` refuses those), so no other job can land on it. Keep a
  runner-name label from the hand-made runner in the list and the workflows that name it need no change.
- **Its own admission.** `job-started` runs glaeda's checks (event, repository, fork, disk floor), then
  `glaeda-hooks/dedicated-admit.sh`, which execs the entry's `admit` with the job's environment; a non-zero exit
  refuses the job. It takes no host lock, capacity unit, root or gui token, and the mini's reservation never refuses it.
- **The gate holds it only for what would fail its job here**: the disk floor and a missing Rust toolchain. Fleet
  builds, reservations, CPU load and heat never hold a dedicated runner off.
- **Warm state kept by role** (optional `keep`: paths under `~/` or `{runnerDir}/`). The installer writes them to
  `<runner>/.glaeda-keep.json`, and glaeda-disk never takes them or anything inside them (`role_keep`), however old:
  for the nightly builder, its `_work/cmux/cmux` checkout and its `~/Library/Caches/cmux-nightly-next/<runner>`
  DerivedData. Everything else of that runner still goes by age: its `_work/_temp` leftovers after 12 h,
  other checkouts, test TMPDIRs and other DerivedData.
- **The watch loop** (optional) is the builder's own, run as `<agent label>.watch` beside the runner, with the
  entry's `env` and the workload PATH. `env` also goes into the runner's `.env`; a declared `PATH` is merged into
  `.path` instead (`runner_path`). `~/` and `{runnerDir}` are expanded on the mini.
- mini-health checks and kickstarts the runner agent like an instance's (`runner_stopped:<name>`).
- `--uninstall --apply` with the same flags deregisters it and removes both agents.

To move a hand-made runner over: declare the entry with the old runner's labels (`gh api
repos/OWNER/REPO/actions/runners/ID`), apply it so the glaeda runner is online beside the old one, then, while the old
runner has no `Runner.Worker`, boot out and archive its LaunchAgents and remove its registration.

### A lowered runner count (surplus instances)

`glaeda-cmux-runner-fleet --apply` installs instances `0 .. runners + gatewayRunners - 1`, then retires every pool
instance it finds installed at or past that count, the same way a dedicated-only member's are retired (below): by the
instance's receipt, with a remove token for the receipt's own scope, deregistered from GitHub and its LaunchAgent and
directory removed. Before this, a count drop (an xl Studio from 10 to 6 runners, 2026-11-03, #1821) left the
instances past it listening and taking side jobs, and their listen claims kept the root runners off. A surplus instance
with a job is never stopped: it is left installed, reported `retire when idle`, does not fail the apply, and the next
apply retires it. Surplus instances are retired only after every declared instance applied: when one fails, each
surplus instance is kept and reported `kept: instances 0-N did not all apply`, because a surplus instance may be the
member's only live listener (a light mini, 2026-11-16: instances 12 and 13 of 0-13). The plan (no `--apply`) names the
instances an apply would retire.

### Dedicated-only members (`runner.dedicatedOnly`)

`"runner": {"dedicatedOnly": true, "dedicated": [...]}` makes a member run only its dedicated runners: no pool
instance, no devCompile, nightlySlot or gateway runner. `glaeda-cmux-runner-fleet --apply` stages the scripts, then
deregisters and removes every pool instance it finds on the member (by each instance's receipt, with a remove token for
the receipt's own scope), then applies the dedicated entries. An instance with a job is never stopped: its uninstall
fails ("the runner has a job") and changes nothing, so drain the mini first (`cmux-ci drain --hosts M`) and re-run.
`glaeda-cmux-runner --apply` refuses a pool instance on such a member; `--uninstall` still removes one.
When every runner the apply would touch on such a member is a repository-scoped dedicated runner (no org-scoped entry,
no pool instance installed), the fleet apply skips the org runner-group check for it: it registers nothing in that
group, and the check is an org-admin read. Every other member keeps the check.

On the mini, under the runner lock every `--apply` holds:
- A dedicated `--apply` refuses while any pool receipt or pool runner directory is there. It enumerates them with
  `os.listdir` (the fleet's listing with `ls`), so an unreadable directory refuses too.
- Otherwise the dedicated `--apply` writes `~/.local/state/glaeda/cmux-runner/dedicated-only.json`. From then on,
  every pool `--apply` on that Mac refuses, whatever manifest it read.
- `glaeda-cmux-runner --clear-dedicated-only --apply` removes the marker deliberately and installs nothing.

A dedicated command's first word may be `{python}`: the hook's own interpreter (`hook_python`), so a command that
loads the hook runs on the Python the hook runs on.

### The nightly-only runners (`glaeda-nightly-only-m4pro`)

Leo, 2026-11-01: "ok just dedicate at least one m4 pro mini just completely to the nightly situation idgaf anymore",
then "i thought 7 and 15 were both capable of being dedicated". cmux7s-mac-mini and cmux15 declare N dedicated
entries each (cmux7s-mac-mini also `dedicatedOnly`; cmux15 keeps its trusted-only pool, which `dedicatedOnly` may
never retire), sharing the label `glaeda-nightly-only-m4pro` plus one `glaeda-runner-<member>-<name>` label per
runner, with:

```json
"admit": ["{python}", "~/glaeda-runner/scripts/glaeda-nightly-only-admit",
          "--hook", "{runnerDir}/glaeda-hooks/glaeda-cmux-runner-hook"]
```

`scripts/glaeda-nightly-only-admit` loads the runner's own hook and reuses its `job_tier`, `dev_compile_refusal` and
`job_class`. It admits only nightly.yml of manaflow-ai/cmux on nightly-next or main from that ref's own nightly.yml
(the reusable workflows it calls run under its workflow ref, so they come with it), and cmux-next.yml's
release-compile on a feat-cmux-next push (nightly-next's promotion gate). It refuses main's DEV daily, the
nightly-next canary and launch smoke, every PR, DEV and side job, and every signing job (the exclusive class): a
signing job needs the whole mini through the capacity ledger, which a dedicated runner never holds, so it keeps its
existing route and claim. The hook's bytes do not change, so the signing-hook trust list needs no new pin. A hook it
cannot load refuses.

Newest run first: nightly-next is promoted about every 6 minutes and a run takes 40-55, so 5-6 runs share these
runners and GitHub gives an idle one the oldest queued job. The runners cannot choose, so on attempt 1 of a nightly-next
push the admission refuses, in seconds, a job of an overtaken run, and the runner takes the next queued job: the cmux
NEXT feed (`appcast-arm64.xml`) lists a build above this run's (run id then the attempt in two digits), so
publication, which is latest-wins, can never take it. Every job up to publish-nightly that runs here yields (never the
legacy-identity, deltas or report jobs). A newer push, or a newer build that is only running, never makes a run yield
(it may still fail; when every run skipped for a newer push, promotions outran every build: cmux #28961), started
jobs are never touched, and an unreadable feed admits. glaeda-update ships the script with the runner files (`RUNNER_FILES`) into
`~/glaeda-runner/scripts`, so a merged fix to it reaches the minis by OTA.

### Trusted dedicated entries (a second host for a trusted pool)

A runner.dedicated entry may declare `trustedRef` and `trustedRepo` (together; `trustedRepo` is the entry's own
`repo`, never an org). glaeda-cmux-runner then gives the job-started hook `--trusted-ref`/`--trusted-repo` for that
runner even on a member that is not trusted-only, so the hook takes only that repository's push and schedule jobs on
that branch, never PR code. Such an entry, and only such an entry, may carry a trusted pool label
(`glaeda-trusted-...`, or a `runner.poolPrefix` namespace's `glaeda-<prefix>trusted-...` such as
`glaeda-promote-trusted-light-xcode-26.6`) when every member that declares that pool is trusted-only on the same ref and repository; any
other pool label stays refused. Its admit runs `glaeda-nightly-only-admit --trusted-ref REF --trusted-repo REPO`,
which admits what the hook's `trusted_refusal` admits, and of that only nightly.yml and the trusted seed
(seed-derived-data.yml), so a host dedicated to the nightly runs no other main push or schedule job there; it still
refuses a signing job. This is how a second mini
serves main's trusted seed pool and the trusted nightly app build's runner label without a trusted pool of its own.
Like every dedicated runner it takes no capacity units, so its jobs run beside the host's other dedicated runners.

### Yielding to a signing job (`yieldToExclusive`)

A dedicated runner holds nothing in the capacity ledger, so a signing job (the exclusive class) on its mini could not
drain it: the job waits until no process works in any runner's `_work`, and a busy builder keeps starting new jobs.
A runner.dedicated entry with `"yieldToExclusive": true` gets the hook's `--yield-to-exclusive`: before its own
admission it waits while a signing job on the mini waits to drain it (its `admit.want` marker names the exclusive
class) or holds it (both gateway tokens taken, which only the exclusive class takes together), for
`YIELD_TO_EXCLUSIVE_WAIT_S` (3 h) at most, then refuses. cmux15's nightly-only runners declare it, with
`trustedNextSigning` on its pool (section 2e). Without the key nothing changes.

That wait is the backstop. A runner that listens through a signing job is handed its label's next job and holds it in
`job-started` until the signing ends, while the same label's runners on another mini are idle: GitHub does not take a
job back. On cmux15 on 2026-11-12 that was 252 min over eight published nightlies (23.5 min at worst, for jobs of
seconds); cmux7s-mac-mini, same labels and no signing, waited 1 min. So the yielding runner's listener gate reads the
same claim (`Gate.exclusive_yield`): it stops an idle listener while a signing job waits or holds the mini, stops a
busy one as its job ends (`JOB_END_FREEZE`), and starts it again once the claim is gone. The label's queue then goes
to a runner that can start it, so a member whose dedicated runners all yield needs a second member with the same
labels.

### Waiting for the CAS writer's slot (`yieldToFleetBuild`)

The writer mini's catch-up fill (hq `build-fleet/catch-up/fill-main.py`) is the only process that puts into the
fleet's compile cache. When it is owed a slot it waits for a moment with no `Runner.Worker`, takes `host.lock`
exclusively and builds for at most its `SLOT_MAX_HOLD` (20 min), yielding meanwhile only to a job past glaeda's
admission. A ledger runner's job waits for that in `job-started` (it takes the host lock); a dedicated runner takes no
host lock, so its job went straight past. On cmux15 on 2026-11-26 (hq#25856) the `trusted-main` runner ran Seed
DerivedData jobs back to back with 8-10 s gaps: the slot took the lock in a gap and lost it to the next seed
(07:58:48Z, 08:17:22Z), and the store took no put in 6 h.

A runner.dedicated entry with `"yieldToFleetBuild": true` gets the hook's `--yield-to-fleet-build`. Before its own
admission, `job-started` waits while a fleet build holds `host.lock` exclusively and has not marked itself yielding
(`<host.lock>.yield`: a spent slot, or a catch-up fill outside one, which stops for the next job anyway). The fill's
own 20 min bound ends the wait; `YIELD_TO_FLEET_BUILD_WAIT_S` (30 min) is the backstop, after which the job is
admitted, never refused. Its listener gate reads the same hold (`Gate.fleet_build_yield`) and stops listening through
it, so a job of a shared label goes to another runner instead of waiting here. Without the key nothing changes.

### Yielding to a build waiting for the host lock (`yieldToWaiters`)

A pool runner's listener gate stops while a build waits for `host.lock` (a fleet build, a lend drain, cmux15's
catch-up fill in its slot), bounded by `GATE_WAITER_MAX_HOLD_S` (10 min) and then waived for `GATE_WAITER_WAIVE_S`.
A dedicated runner's gate never read those waiters, so a builder beside a waiter kept starting jobs. A
runner.dedicated entry with `"yieldToWaiters": true` gets the hook's `--yield-to-waiters`, and its gate reads the
waiters exactly as a pool gate does: it stops an idle listener and freezes a busy one as its job ends
(`JOB_END_FREEZE`). `job-started` does not change: a job already handed to it runs. cmux15's `trusted-main` declares
it. Its Seed DerivedData jobs build from the same local CAS as the catch-up fill, the compiler CAS store's only
writer, and the label's other servers (cmux7s-mac-mini, ultra1) take the job meanwhile. Without the key nothing
changes. A `user` entry cannot declare it (the waiter spans are the member user's state).

The same gate also stays off while the yielding build itself holds `host.lock` (`<host lock>.yield`, the fill), not
only while it waits (`YIELDER_KEEPS_ITS_TURN`). Before this, a pool gate's rule that a yielding holder leaves the host
free let the listener take the next seed the moment the fill got the lock, and that job preempted it. Seeds come back
to back, so the fill never finished. The hold is bounded per holder by `GATE_YIELDER_MAX_HOLD_S` (20 min, then waived
for `GATE_WAITER_WAIVE_S`; 0 turns it off). Pool runners and the nightly slot still listen through a yielding holder.

### Nothing else beside the nightly (`NIGHTLY_ALONE`)

Leo, 2026-11-12: "Nothing else on it: no light jobs on that machine during a nightly", and "THE WHOLE POINT IS
'WHEN IT'S IDLE'". A dedicated builder (every runner.dedicated entry: the nightly-only and trusted nightly runners)
holds nothing in the capacity ledger, so the pool runners beside it never saw it: on ultra2 at 2026-11-13 06:57Z the
nightly's `build-nightly-app` ran on its nightly-only-xl runner while four pool runners there ran PR jobs and the idle
catch-up ran too, at load 53. Now, while a dedicated builder (or a `--trusted-next-nightly` runner, NEXT's app build
route) on a Mac has a `Runner.Worker`:

- every other runner's listener gate there (`Gate.nightly_alone`, read again in `confirmed()` right before a stop)
  stops an idle listener, and a busy one as its job ends (`JOB_END_FREEZE`), so GitHub hands the job to another Mac;
  it listens again once the builder's job ends. A gate keeps its reading `NIGHTLY_ALONE_READ_S` (10 s);
- `job-started` waits `NIGHTLY_ALONE_WAIT_S` (15 min) at most for that job to end, the backstop for a job handed over
  in the gap, then admits with a note (a busy Mac makes a job slower, never fails it);
- `glaeda-idle-warm` starts no catch-up or fuzz run, and stops a running catch-up.

The nightly's own runners never wait: a dedicated runner, the nightly slot, the trusted nightly and signing runners,
and any nightly-tier or signing job. The backstop's wait counts against the job's setup budget, like the disk turn's. A job already running when the builder starts finishes; nothing is preempted. A process
table the gate cannot read holds nothing there (`job-started` still waits); `glaeda-idle-warm` counts it as busy.

### A LAN relay for an owner-only runner (`lanRelay`)

macOS Local Network privacy refuses a LAN connection from every process under a runner, Apple's `/usr/bin/ssh` and
`/usr/bin/nc` included (Local Network Privacy, below). A trusted runner.dedicated entry on a `dedicatedOnly` member may
declare `"lanRelay": "A.B.C.D:PORT"`, one private (RFC 1918) address and port, and its jobs reach exactly that port:

- glaeda-cmux-runner installs `<agent label>.relay` beside the runner agent, a socket-activated LaunchAgent with no
  key and no environment. launchd owns the Unix socket `~/.local/state/glaeda/lan-relay/<name>.sock` (mode 0600, in
  a 0700 directory of the runner's user). For each connection it starts `/usr/bin/nc -G 5 -w 900 A.B.C.D PORT`
  (`inetdCompatibility`), so nc has no non-Apple ancestor and Local Network privacy lets it through.
- A job connects with `ssh -o ProxyCommand='/usr/bin/nc -U <socket>'`. A Unix socket is not the LAN, and ssh still
  checks the host key it pins.
- Nothing a job sends chooses the destination, and the address is in the member's manifest entry, never in a job.
- Each connection ends at either side's EOF, after 5 s with no connect, or after 900 s with no byte either way. Between
  connections launchd only holds the socket.
- One host with several wired adapters (one per Studio Display, so its LAN address depends on which display it is
  plugged into) may list them instead: `"lanRelay": ["A.B.C.D:PORT", "A.B.C.E:PORT"]`, at most 4, distinct, every one RFC 1918, all on one port
  (`LAN_RELAY_ADAPTERS`). Per connection launchd then starts Apple's `/bin/sh` with a fixed loop that runs
  `/usr/bin/nc -G 5 -w 900 ADDRESS PORT` for each address in order and stops at the first that connects (nc exits 1
  only when it could not connect; a connected session ends the loop whatever its status). The addresses are
  arguments, never script text, and no name is resolved, so the trust stays these declared addresses of one host,
  one port. A single string, or a list of one, keeps plain nc.
- A LAN address is a DHCP lease: when it moves, a declared list goes dark, and the next device on an old lease answers
  there instead (ssh refuses its host key, so the route is lost, not trusted). Beside `lanRelay`, an entry may declare
  `"lanRelayFollow": {"tailnetIp": "100.x.y.z", "node": "<stable node ID>", "within": "A.B.C.0/24"}`
  (`LAN_RELAY_FOLLOW`). Per connection the relay's loop then asks the mini's own tailscaled (LocalAPI `whois` over
  `/var/run/tailscaled.socket`, with Apple's `/usr/bin/curl`; nothing leaves the Mac) for that node, checks the
  answer's stable ID, and tries first every IPv4 endpoint the node itself advertises inside `within` (a private /8, /16
  or /24), on `lanRelay`'s one port; then the declared addresses, in order. Apple's `/usr/bin/plutil` reads the
  JSON. An endpoint outside the prefix, or not digits and dots, is never tried; another node's answer, or no
  tailscaled, leaves only the declared addresses. The trust stays one host's own addresses on one port inside one
  private prefix, and ssh still checks the host key it pins.
- Refused: any address outside RFC 1918, an entry without `trustedRef` (so a pull request's code never runs beside the
  relay), and a member without `runner.dedicatedOnly` (so no other runner of the same user shares the Mac).
- `glaeda-cmux-runner-fleet --apply --hosts M` installs it. Dropping the key, or `--uninstall`, boots it out and
  removes its plist and socket. mini-health counts it as glaeda's (`com.teamleaderleo.glaeda.*`).

This deliberately crosses macOS Local Network privacy for one host (one address, or its declared adapter addresses)
and one port on an owner-only mini.

### A runner in its own macOS account (`user`)

Every other glaeda runner on a mini runs as the member's one user (its `ssh_user`), PR runners included. A trusted
runner.dedicated entry may instead declare `"user": "<macOS short name>"`, and its runner runs as that account: its
directory, `_work`, receipt and LaunchAgent live in that account's home, and it loads into that account's own
`gui/<uid>` session. Use it for a runner whose jobs hold something no PR job may reach, such as a production test
account's session and a token (cmuxterm-hq#13863): a PR job on the same Mac then never shares a macOS user with it.

```json
{"name": "hq-two-mac-a", "repo": "OWNER/REPO", "trustedRef": "refs/heads/main", "trustedRepo": "OWNER/REPO",
 "labels": ["glaeda-hq-two-mac-a"], "admit": ["/usr/bin/true"], "user": "cmuxci-gui-01"}
```

- Allowed only on a trusted entry (`trustedRef` and `trustedRepo`, registered at that repository even when the
  member's pools are org-scoped), so only merged code of that branch runs in the account (push and schedule jobs).
  Refused: root, the member's own `ssh_user`, a name outside `[a-z_][a-z0-9_-]{0,31}`, and `user` together with
  `lanRelay`, `yieldToExclusive` or `yieldToWaiters` (each is the member user's: its relay socket, its capacity
  ledger, its waiter spans).
- `glaeda-cmux-runner-fleet --apply` stages the scripts into that account's home and runs
  `glaeda-cmux-runner --dedicated NAME --apply` over `ssh -l USER MEMBER` (the same options; the token on stdin). The
  plan names the user per entry. When ssh as that user fails, that entry alone fails, reported `missing: user-ssh`.
- `glaeda-cmux-runner --dedicated NAME` refuses, changing nothing, when run as any user but the entry's (so the
  member user's apply never installs it), and an entry without a user refuses any account but the member's
  `ssh_user` (the staged manifest carries it).
- The install makes the account's home and the runner directory 0700 (a macOS home is readable by every local user)
  and reads the modes back. Its hook keeps its ledger files in `~/.local/state/glaeda/cmux-runner/capacity` of that
  account (`--capacity-dir`), never the member user's shared capacity directory, and takes no capacity unit, like every
  dedicated runner. It writes no dedicatedOnly marker. The member user's runners never see it: their disk reserve,
  idle eviction and `glaeda-disk` work in their own home.
- A protected toolchain (PROTECTED_TOOLCHAIN). The member user's PR jobs can write what that user owns (Homebrew
  under `/opt/homebrew`, an Xcode it installed, its home), so a user entry execs none of it. The fleet runs the
  installer as `PATH=/usr/bin:/bin:/usr/sbin:/sbin DEVELOPER_DIR=/Library/Developer/CommandLineTools /usr/bin/python3`.
  The hooks run on `/usr/bin/python3` (unless `--python` names another one that passes the check). The runner agent,
  the listener gate, the watch agent and `.path` hold only the system directories plus the entry's declared `PATH`
  entries, with `DEVELOPER_DIR` pinned to the Command Line Tools. Before anything else, `--dedicated` checks the
  installer's interpreter, the hooks' interpreter, the Command Line Tools' `python3`, every PATH directory and each
  admit and watch command. Each path, its resolved target and every directory above them must be owned by root or by
  the account itself, with no group or other write bit. If any fails, the whole install is blocked (`toolchain`,
  `missing: protected-toolchain`). A job that needs Xcode chooses one itself; the probes should not need one.
- Not reached from the member user: `glaeda-update` refreshes only that user's hooks, and mini-health, idle-warm and
  `glaeda-disk` read only its home. A hook change reaches a user entry by `glaeda-cmux-runner-fleet --apply`.

Before the first apply, once per host and outside glaeda (root, or a person at the Mac):

1. SSH for the operator's key into that account: append the operator's public key to `~USER/.ssh/authorized_keys`
   (`~/.ssh` 0700, the file 0600, both owned by USER) and allow USER in Remote Login
   (`sudo dseditgroup -o edit -a USER -t user com.apple.access_ssh`, when Remote Login is limited to listed users).
2. The account logged in to its own GUI session (`launchctl bootstrap gui/<uid>` needs one).
3. A person grants Screen Recording and Accessibility inside that account to what its jobs run; macOS keeps those
   grants per user, and no command grants them.

## 2e2. Other repositories on the same minis (org scope)

Registered to `manaflow-ai/cmux`, the runners serve only cmux. To let another repository of the org use
the pools, register them at org scope into a runner group and allow that repository in the group:

1. An org owner creates the `glaeda-minis` runner group (Settings, Actions, Runner groups): selected
   repositories `manaflow-ai/cmux` plus each guest repository, public repositories allowed (cmux is
   public; fork PRs are refused by the hook, not the group). Or the owner grants the operator the
   organization permission to manage runners and runner groups, and the operator does it.
2. `glaeda-cmux-runner-fleet --apply --org manaflow-ai --group glaeda-minis --migrate-from-repo manaflow-ai/cmux`
   deregisters each member's repo runners and registers them in the group, one member at a time, so
   the other members keep taking cmux jobs. Members with a trusted-only runner (2e) are skipped and
   stay on their repository. Before touching any member it checks that the group exists and allows
   the repository, and it mints each registration token before deregistering, so a missing
   permission changes nothing. Each instance's receipt decides what happens: already in the org, it
   is only re-applied; registered elsewhere, it is left alone. Re-running after a partial migration is
   safe, and an instance deregistered but not re-registered reports `NO RUNNER`. Run it when the pool
   is quiet: deregistering stops a job that is running on that member, and the runner directory
   (with `_work`) is recreated, so each instance's first jobs afterwards are cold.
3. Adding a later repository is only a group edit:
   `gh api -X PUT orgs/manaflow-ai/actions/runner-groups/GROUP_ID/repositories/REPO_ID`.

At org scope the hook admits any repository of the org (`--allowed-owner`) under the same event, fork
and disk rules. Job ids in the hook's table are cmux's (`--home-repo`, default `manaflow-ai/cmux`); a
guest repository's job never takes a canonical root or the persistent-DerivedData token, whatever its
id. It costs 4 units (isolated), or 2 units when its id ends in `-light`, or 1 unit plus the one
simulator token when its id ends in `-sim` or `simulator`. A repository the hook cannot identify is a
guest. cmux jobs wait for room with no time limit (its rescue workflow moves one that waits too long); a
guest has no rescue, so it waits up to `--guest-wait` (600 s) for room before it is refused. Guests share
the runner user's `$HOME` and `/Users/Shared/cmux-build-fleet`, so the trust boundary is anyone who
can push a branch to any repository in the group (outside collaborators and bots such as Dependabot
included), and these hosts hold no secrets.

## 2f. Canonical roots

Compiles build in a canonical root (/private/tmp/cmux-ci; cmux#14338 adds /private/tmp/cmux-ci-2 and on),
and app-host test consumers restore a product there with `rm -rf <root>/src`, because `#filePath` is baked
in at the producer's root. So one root job per root per mini:

- Root jobs are compile (macos-compile-admission and any unknown job id), compile-gui (test-e2e's `build`:
  a producer that takes the gui token later, in its own step with take-gui, and no persistent-dd: it only
  clones its root's kept state, which the root token already guards), gui (tests-build-and-lag,
  app-host-test-rerun's `rerun`, test-e2e's `test`), gui-step (app-host-unit-tests: a gui job that takes
  the gui token with take-gui before its restore step takes the root, the order gui jobs take them in) and
  product (cli-product-tests, which also holds the gui token).
  Each also takes an exclusive `capacity/root-k.token` (k = 1 to `canonicalRoots`), and the hook writes `CMUX_CI_CANONICAL_ROOT=<root k>` to `$GITHUB_ENV` and
  `$RUNNER_TEMP/glaeda-canonical-root`. The root follows the token, never the runner instance.
- Light jobs take no root.
- Seed jobs (seed-derived-data.yml's `seed`, trusted runners only) take 5 units and no token: the seed
  key names the root, so the job holds that root itself with `glaeda-canonical-root take <root>` before
  it clears it. On a trusted mini with 2 runners, 14 units and `canonicalRoots` 2, two seeds (one per
  root) run at once; with one runner nothing changes.
- The nightly app build (nightly.yml's `build-nightly-app`, trusted runners only) is isolated: no token, and 3
  units, its measured p75 cores (`JOB_CORES`). It compiles into its own workspace, so it never holds a root a seed on the same mini waits for.
- `defaults.runner.classes.<class>.canonicalRoots` (default 1, at most `runners`) runners per mini
  (instances 0 and up) also carry the root pool label `glaeda-root-<class>-xcode-<version>`. Root jobs
  should run on that label, so GitHub queues them until a root runner is free instead of handing one to a
  runner whose mini is already busy in its root (a "canonical root token is taken" refusal).
- Each root runner also carries `glaeda-runner-<runner name>`, a static label naming only itself. cmux's
  picker reads which root runner kept a warm build of a run's merge base and puts that label in compile
  admission's runs-on, so the routing App only reads runners and nothing writes labels at job time.
- A root runner tries its own root first (instance i, root i+1), then any free one. A
  macos-compile-admission of a pull request tries before that the root whose kept build is warm for it:
  cmux's `owned_build_state.py keep` stamps `<CMUX_OWNED_STATE_ROOT>/[cmux-ci-k/]stamp.json` with
  `warm: [<merge base sha12>, "pr-<number>"]`, and the hook matches the event's `pull_request.base.sha`
  first, then its number. The picker routes by the mini's keys, so this sends the job to the right tree
  on a two-root mini; the admission line ends with `warm for <key>` when it did.
- Before the exact keys, the hook ranks the free roots by predicted compile (cmux#14778,
  `warm_root_costs`): main's app Swift files between each kept build's merge base and the event's base
  (the seed prefetch's blobless mirror `ci/.prefetch/cmux.git`, trees only, 3 s for all roots), plus the kept
  pull request's own files from its stamp (`pr_app_swift_files`) and the job's own (the event's
  `changed_files`, an upper bound), neither of which counts when the kept build is the same pull request's; a
  build of the job's pull request parked on the root (`pr-builds/pr-<n>`, which admission swaps back in)
  counts as that root's kept build. All that is put
  into the tiers of cmux's fitted model (`ci/warm-distance-model.json`, which admission copies there;
  near 140 s, far 267 s, rebuild 401 s by default). The cheapest root goes first, the runner's own root on
  a tie; the admission line ends with `predicted <s> s <tier>`, and the job gets the per-root predictions
  in `GLAEDA_WARM_ROUTE` for cmux's admission record. Any missing commit, stamp field or model, or an
  error, falls back to the exact keys.
- The other runners (instances `canonicalRoots` and up) carry the side pool label
  `glaeda-side-<class>-xcode-<version>` instead. cmux's light side-lane jobs run on it
  (`vars.CI_SIDE_LANE_RUNNER`, cmux#14391), so they never hold a root runner. A class whose
  `canonicalRoots` equals `runners` has no side runner, so do not point that variable at it.
  A side runner also carries every other class's side label (glaeda_fleet_labels.side_classes(): a
  std side runner carries `glaeda-side-light-xcode-<version>` and `glaeda-side-xl-xcode-<version>`, a light
  one `glaeda-side-std-xcode-<version>` and `glaeda-side-xl-xcode-<version>`), so GitHub hands a side-lane
  job of any class to whichever idle side runner listens first, and the hook admits it by the job's own
  measured need (HEAD_FIT, the capacity ledger, the listener gate). Until 2026-11-21 the spill went only
  downward (a std job never landed on a light mini); Leo, ask-4c7dba8681: "the light mac minis dont seem to
  be doing much of anything and we're underutilizing the ultras", after "accept all labels", with 151
  side-std jobs queued while light minis sat under 10% CPU. DEV slots keep the downward rule
  (dev_classes()). cmux's runner-label-reconcile.yml sets already-registered runners' labels to
  widened_labels() on a schedule.
- `guiRunners` (0 to `runners - canonicalRoots - fastRunners`, default 0) makes the last instances (`runners - 1` down) the
  mini's gui-role runners. The last of them is the console gui runner. It carries
  the gui pool label `glaeda-gui-<class>-xcode-<version>` and neither the pool, root, side nor
  `glaeda-ios-sim` label, and its job-started hook passes `--gui-runner`. cmux's GUI jobs (app-host shards,
  tests-build-and-lag) run on it, so GitHub hands each mini at most the one GUI job its gui token allows,
  and a second one waits in GitHub's queue for any mini's gui runner. Before, two root runners shared one
  gui token and GitHub gave the second GUI job to the other root runner, which waited up to 240 s and
  refused (10 of 17 refusals in the hour to 2026-09-26 03:40Z). It is never a root runner, so
  `canonicalRoots + guiRunners` is at most `runners`. Admission is unchanged: a GUI job takes 1 unit, the
  gui token (an app-host shard in the step before its restore instead), and the producer's root in its
  restore step. The other gui-role runners (session runners, `--session-runner`) carry only the session pool
  label `glaeda-session-<class>-xcode-<version>`; the console gui runner carries it too only with `guiRunners` 1,
  where it is the mini's one gui-role runner. Session-only jobs, which need a logged-in session but not the
  console token, target the session label. A session runner listens with 6 free units (`--fit-units`, its
  costliest job: generated files, action exports), and one per mini listens without them, its job then waiting
  there ahead of new side and root jobs (SESSION_FIRST, above), while the console gui runner listens with 1 (an
  app-host shard's cost), so with session runners it leaves session jobs to them. With `guiRunners` 2 one session job runs
  beside a console job, while console jobs (classes `gui`, `gui-step`, `product`) still reach only the console gui
  runner, one at a time. Rolling it out is a
  cmux change pointing those jobs at the session label, an hq `build-fleet/mini-fleet.json` change, and
  `glaeda-cmux-runner-fleet --apply` per mini. `resource.guiRunners` in the route document still counts one
  per mini (gui tokens).
- `fastRunners` (0 or 1, default 0) makes the last instance (`runners - 1`) the mini's fast runner; with
  `guiRunners` set too, the gui runners move down one. It carries the fast pool label
  `glaeda-fast-<class>-xcode-<version>` and neither the pool, root, side, gui nor `glaeda-ios-sim` label, and its
  job-started hook passes `--fast-runner`. cmux-next's `fast-tier` job (`cmux-next.yml`) run there is admitted as
  class `fast`: the two fast tokens and none of the shared capacity units, so it no longer queues behind the side
  lane (median 38.5 min, p90 73 min before). The same job on a side runner keeps its `isolated` cost (2 shared
  units), and any other job on the fast runner keeps its own cost and never takes a fast token.
  `canonicalRoots + guiRunners + fastRunners` is at most `runners`. Turning it on or off changes instance
  labels, so it needs `glaeda-cmux-runner-fleet --apply` (refused while jobs run), by an operator with org admin.
- `gatewayRunners` (0 to 2, default 0) adds that many gateway runners after the pool instances (instances
  `runners` and `runners + 1`; `runners` itself and every pool instance's labels and hook stay as they are). Only
  on a dedicated member without `trustedRef` or `poolPrefix`. A gateway runner carries the gateway label
  `glaeda-gateway-xcode-<version>` (no class: one label spans every class's gateway runners) and none of the pool,
  root, side, gui, session, fast or `glaeda-ios-sim` labels; its job-started hook passes `--gateway-runner` and no
  `--test-keychain`. It runs only cmux's thin `cmux-ci` client jobs, which submit to the cmux-ci controller and
  wait with about no CPU on the mini (the hook's `GATEWAY_JOBS`, by workflow file and job id: `cmux-next.yml`'s
  `app-compile-fleet`, `swift-canary-fleet`, `release-compile-fast`, `fast-tier-fleet`, `swift-test-fleet` and
  `daemon-test-fleet`, `fleet-compile-check.yml`'s `compile-check`, `fleet-test-compile.yml`'s `compile` and
  `cmux-next-tip-test-compile.yml`'s `compile`, and the feat-cmux-next evals on `CI_EVAL_STEP_GATEWAY`:
  `cmux-next-perf-bench.yml`'s `bench`, `cu-driver-eval.yml`'s `eval` and `screen-stream-eval.yml`'s `eval`, whose
  steps run on the bench mini or a measure worker, and `native-sidebar-gallery.yml`'s `capture`, which submits the native sidebar suite to a
  display worker and leaves its PNG archive in fleet storage, and `cmux-next-ios-try-ahead.yml`'s `build-ahead`, which
  submits the cmux Dev device-app build `try.sh` reuses, and `cmux-next-ios-gestures.yml`'s `gestures` and
  `cmux-next-ios-keyboard-motion.yml`'s `bench`, which each submit one iOS simulator suite step, and
  any home-repository job whose id ends in `-fleet` (`GATEWAY_FLEET_SUFFIX`, the name cmux gives its thin
  clients, so a new one such as `cmux-next-ios-kit.yml`'s `link-ffi-fleet` needs no change here)); job-started refuses any
  other job at once. Its gate is never held
  for CPU saturation or the shared units, only for memory pressure, the disk floor, heat, the fleet's host claim,
  a nightly job waiting on the mini, a signing job waiting for the gateway tokens, or both gateway tokens taken.
  Its job is admitted as class `gateway`: one of the mini's two tokens `gateway-0`/`gateway-1` and no shared unit;
  while it waits for one (600 s at most) it writes no `admit.want` marker, so it holds no other runner. A signing
  job (`exclusive`) takes both gateway tokens as well. Route a gateway label's jobs with
  `CI_COMPILE_CHECK_GATEWAY` (and `CI_TEST_COMPILE_GATEWAY`) once its runners are online; roll back by setting the
  label they had before. Adding gateway runners adds instances, so it needs `glaeda-cmux-runner-fleet --apply`.
  **Detector for a new client missing admission:** a job refused during `Set up runner` names its exact
  workflow/job pair outside `GATEWAY_JOBS`. Native gallery run `43727447109`, job `132852374607`, at
  `d5e1b4e6da9e0d6ccbc6d6dd965ee764409a35ef` exposed this on 2026-11-15. Check the client-only workflow and
  add only its home-repository pair; `HookTest.test_the_gateway_runner_refuses_every_other_job` verifies that
  pair is admitted while another job, another workflow and a guest repository are refused. After merging,
  the normal release and `glaeda-update` hook refresh must reach the runner before retrying the job; no
  controller change or runner restart is needed (see `docs/GLAEDA_OTA.md`).
- A desktop VM runner is a future, disabled design. It may use the GUI label and a distinct `gui-vm`
  accounting token, but the guest must not receive read-write access to the host capacity ledger. A
  host-side broker, immutable VM ownership receipt, and atomic runner drain are required before any
  enrollment or lifecycle mutation. The VM runner carries no root, side, iOS, or compile label. See
  [`MACOS_DESKTOP_VM.md`](MACOS_DESKTOP_VM.md).
- `compileSlots` may not exceed `canonicalRoots`: every compile holds a root.
- `declared_pools` and glaeda-route count only the pool labels; the root and side labels split each mini's
  runners between them.
- With `canonicalRoots` above 1, consumers (gui and product jobs) take no root at job start. Their restore
  step runs `/Users/Shared/cmux-build-fleet/bin/glaeda-canonical-root take <root> --wait 1800` for the
  producer's root (the path from the product receipt, or N). The job-started hook (of every runner, a dedicated one too) links that path to its
  runner's generated shim, which runs the hook's `take-root`: an exclusive `root-N.token` held by a second
  detached holder tied to the job's Runner.Worker and released by job-completed. A re-take of a root the
  same job already holds (a compile restoring its own product) is a no-op. It exits 1 when the root is
  still busy after the wait, and 2 for a bad root or outside a runner job.
- A root's token comes free when its job ends, but its processes may not have. A step that ignores the
  runner's SIGINT and SIGTERM has its process tree killed, and what xcodebuild started outside that tree
  (its build service and compilers) keeps writing the root for seconds (cmux run 36312829569: the next
  holder's `rm -rf <root>/src` failed with "Directory not empty"). So whenever a job takes a root, at
  admission or with `take`, the hook first stops this user's leftovers still using it: a process with a
  working directory in the root (lsof) or an argument naming a path inside it (ps) that is under no live
  Runner.Worker. SIGTERM, then SIGKILL after 3 s, for up to 15 s. Processes of live jobs are spared (a
  job that switched roots may still name its old one), and so is the hook itself. The admission line or
  take-root's stderr says `stopped N leftover process(es) in <root>`.
- A producer's root this mini does not have (a product compiled at `/private/tmp/cmux-ci-2` on a two-root
  mini, restored on a one-root mini) is still a valid path to alias: nothing compiles there on this mini.
  Every taker holds that root's `root-N.token`, so two jobs never own its alias at once. A consumer that
  already holds every root this mini has (its admission on a one-root mini) takes it beside them, as an
  exception to one root per job; it cannot deadlock, since the root's other takers hold none of this mini's.
- A second, different root is refused (exit 2): two jobs taking two roots in opposite orders would deadlock.
  `take ROOT --switch` swaps instead.
  - It waits for ROOT while still holding the old root, and lets the old one go only once ROOT is held.
    A timeout (exit 1) leaves the job on its old root, never without one.
  - Two switchers after each other's root both time out, so callers keep `--wait` short.
  - On success it writes the new `CMUX_CI_CANONICAL_ROOT` to `$GITHUB_ENV`.
  - It only works when each held root has a live holder of its own: one taken with `take`, or the
    admission root of a `ROOT_SWITCHERS` class (compile-gui, test-e2e's `build`), which the hook hands to
    a separate holder at admission.
  - A build that finds a product to reuse at another root switches to it. The caller must be done with
    the old root.
- `glaeda-canonical-root take-gui [--wait S]` holds the mini's gui token from that step to the end of the
  job, with a third holder (`<holder>-gui.pid`) that job-completed releases. It is a no-op when the job
  already holds gui from admission. It exits 0 when held, 1 when still taken after the wait, and 2
  outside a job.
  - A job in take-gui holds a root, while a gui job waiting in take-root holds gui: opposite lock orders.
    So every take-root waiter writes `capacity/root-k.want-<pid>`, containing `gui` when its job holds
    the gui token. take-gui exits 3 at once when a gui holder is waiting for a root this job holds. The
    caller then leaves its console-session work to another job and finishes, which frees the root.
    Waiters rewrite their markers every second. take-gui removes a marker older than 10 s or with a dead
    pid, so a killed waiter's leftover cannot make it give way.
- Jobs the hook does not know (seed-swiftpm-manifests, anything new) are pinned to root 1, because they use
  /private/tmp/cmux-ci themselves. Ids that other workflows reuse (`build`, `test`, `lint`) are classed by
  (workflow file, job id) from `GITHUB_WORKFLOW_REF`, so with `canonicalRoots` above 1 test-e2e's jobs are
  not pinned: `build` takes root 1 when free, else any free root (root 1's seeds and caches are the ones main
  publishes; it keeps no per-root state), and reads it from `CMUX_CI_CANONICAL_ROOT`. `test` is a consumer and
  takes the producer's root in its restore step.

## 2g. iOS simulator runners

A host with the `ios-simulators` role carries `glaeda-ios-sim` when the installer also finds every runtime
build the manifest's `ios_simulator.runtimes` declares available (`xcrun simctl list runtimes -j`, matched on
`buildversion`). The build is pinned, not any 26.x: Xcode 26.6 refuses simulators that are not its iOS 26.5
SDK's runtime (23F77), so a 26.3.1-only mini fails every iOS job. No declared runtime means no label. If simctl gives no usable answer, the runner keeps
the label it registered with, so a CoreSimulator hiccup never re-registers it. iOS jobs use
`runs-on: [glaeda-std-xcode-26.6, glaeda-ios-sim]` through the owned-pool picker, so a job never lands on a
mini without a runtime (cmux14 has none). The picker must count ios-sim capacity before workflows depend
on the label, or a job could wait for a label no online runner has.

Hook classes:

- `mobile-core-package` is `isolated` (3 units, `JOB_CORES`; own SwiftPM `.build`, no canonical root).
- `ios-simulator-build` (3 units, `JOB_CORES`) builds and then boots the simulator to run its tests. On a mini
  whose simulator ceiling is 1 it stays `isolated`, as before (no token, up to 3 at once); above one
  (`SIM_SLOT_JOBS`) it is a `simulator` job at its own cost: a token copy, `GLAEDA_SIM_SLOT`, and the sim-first
  runner takes it.
- `ios-simulator` and `screenshots` are `simulator` (1 unit, p75 0.28 cores per job), plus a copy of the
  `simulator` token: they reuse, erase and boot named devices in the user's one CoreSimulator service. A job
  refused only for that token waits for it at job start, as any capacity wait does.
- Simulator copies are dynamic (`SIM_DYNAMIC`; Leo, 2026-11-17: "hm why 3 tho shouldn't this be more dynamic? i
  think it's finally time to start getting these things done"). No count is set by hand: the token comes in copies
  (`simulator`, `simulator-1`, ...), and the job is told its copy as `GLAEDA_SIM_SLOT` in `$GITHUB_ENV` and
  `$RUNNER_TEMP/glaeda-sim-slot` (a ci-step: `sim_slot` in its admit answer), so a workflow can boot devices of its
  own slot. Copy 0 is always admissible; a later copy only while, measured now, one more simulator keeps the host
  under the 90% line (Leo, 2026-11-19; it was his 80% line), and the refusal names the term that failed:
  - free RAM (`kern.memorystatus_level`) less one simulator's RSS stays at least 10% of the RAM;
  - load1 under 0.95 of the cores;
  - memory pressure green (level 1);
  - swap not growing (used swap rose under 256 MiB in 5 minutes; `vm.swapusage`, parsed as cmuxterm-hq's worker
    does).
  The only number is a hard ceiling computed on the host: floor((RAM - reserve) / one simulator's p95 RSS), the
  reserve being 10% of the RAM (at least the RAM floor). One simulator's RSS comes from the needs file (the
  `simulator` class row, else `test-ios.yml/ios-simulator-build`; `rss_peak_mib_p95`, else `rss_peak_mib_p90`),
  else 4.5 GiB. `glaeda-cmux-runner-hook needs` prints the ceiling and where it came from. The sim-first runner
  listens while any copy is admissible. glaeda-disk's device eraser holds `simulator-copies.gate` and every copy;
  a copy past the first is taken only under that gate shared. Kill switch: `GLAEDA_SIMULATORS_OFF=1` in the runner
  environment, or `touch` `simulators.off` in the capacity ledger (live), and no simulator copy is taken.
  `runner.classes.<class>.simSlots` and the hook's `--sim-slots` are ignored (a deprecation line says so). No label
  carries a simulator count: a simulator mini has `glaeda-ios-sim` alone (`glaeda-sim-slots-<N>` is no longer
  written), and its sim-first runner is online exactly while one more simulator is admissible.
- A build worker's `simulator` ci-step (cmuxterm-hq's `scripts/ci/cmux-next-ios-sim.sh` steps) is admitted only on
  a mini where a runner registered with `glaeda-ios-sim` (its install receipt says so). It takes the same
  `simulator` token, plus an isolated build's 4 units because it also builds the app, and holds them until
  release. So it never runs beside a PR simulator job or glaeda-disk's device-data erase. `fits` reports
  `simulator_host`, and the worker advertises its `simulator` label by it. The worker is a system LaunchDaemon,
  and simctl run from there finds no CoreSimulatorService. So the worker starts the step through
  `launchctl asuser` in the build user's domain, where the runners' one service runs.
- `validate` (ios-streamed-validate) stays on Blacksmith. It binds fixed ports, restarts a local Postgres
  under /tmp, changes the GUI session (open, launchctl setenv, system dark mode) and writes credentials
  to `$HOME`.

### The sim-first runner (`simRunners`)

`runner.classes.<class>.simRunners: 1` adds one instance after the pool and gateway runners
(instance `runners + gatewayRunners`) on a member that carries `glaeda-ios-sim`. It carries only
`glaeda-sim-xcode-<version>` (no pool, class role or `glaeda-ios-sim` label, so no compile reaches it) and passes
`--sim-runner`. Its gate ignores the shared units (SIM_FIRST): it listens while the mini's `simulator` token is free
and no simulator, nightly or signing job waits there, and it keeps every host hold, including CPU saturation,
because simulator jobs measure frame rates. A job it takes waits on the mini for units, and its `admit.want` marker
(lane `sim`) holds the root, side and session listeners and later admissions, so the next freed units are its. The
priority lapses after `GLAEDA_RUNNER_SIM_FIRST_S` (default 20 minutes). It reserves nothing while idle.

Without it, a full mini's gate stopped every runner carrying `glaeda-ios-sim`: on 2026-11-14 at 13:30Z cmux's iOS
picker read `0 glaeda-ios-sim free` and sent run 43600021760's phone cells to Blacksmith macOS, which queued them
40 minutes. cmux's picker routes simulator jobs to the sim label when such a runner is online and idle.

## 2h. Test keychain

The cmux user's login keychain is locked in the runner's launchd session, so tests that add keychain items
fail with errSecInteractionNotAllowed. On PR runners (not trusted ones) the job-started hook creates
`~/Library/Keychains/cmux-ci.keychain-db` with an empty password and no lock timeout, unlocks it, and makes
it first in the user search list and the user's default keychain. It holds test junk only, and every PR job
can read it.

Unlock state is per security session, and every runner's LaunchAgent but the gui and session runners' has
`SessionCreate`, so their unlock never reaches the desktop. There the default keychain stayed locked, and Spotlight put "Spotlight wants to
use the cmux-ci keychain" over UI tests (cmux run 36309272077). The hook therefore also writes and kickstarts
`com.teamleaderleo.glaeda.test-keychain-unlock`, a LaunchAgent limited to the Aqua session that runs
`security unlock-keychain` on the test keychain. Its RunAtLoad unlocks it again at every login.

The unlock alone does not clear a prompt that is already up. At every login the keychain starts locked in the
new desktop session, and daemons ask for the default keychain within seconds, usually before the agent runs.
securityd queues one SecurityAgent prompt per request and keeps it after the keychain is unlocked. Killing
SecurityAgent cancels only the prompt on screen; securityd starts a new one for the next queued prompt. On
cmux14 and cmux8s (2026-09-27) prompts queued at the 09-26 reboot were still up the next morning, and the
assistantd one came back each time the cmux e2e action closed SecurityAgent (cmux run 36317492985). So after
the unlock the agent kills SecurityAgent until no queued prompt has started it again for 15 s (at most 30
kills): the next queued prompt takes 6 to 9 s to appear (cmux-mac-mini, 2026-09-27), so stopping at the first
quiet check a second later left it up. It does so at every job start and every login. No keychain prompt is wanted on a PR mini. When the hook changes the
agent, it boots the old one out before loading the new one, since a loaded agent keeps running its old
program.

`cmux-ci` stays the user's default keychain. `swift test` runs in a runner's own session, where the login
keychain is locked, and tests that add items without naming a keychain need an unlocked default. The
default is per user, not per session: macOS refuses `security list-keychains -d dynamic -s` and
`default-keychain -d dynamic -s` ("The specified preferences domain is not valid"). UI and app-host tests use
the desktop's session anyway: their xcodebuild goes through `launchctl asuser`, which joins it.

Crash and panic dialogs have the same shape. Diagnostics Reporter draws "Your computer was restarted because
of a problem" after a kernel panic and "cmux DEV cannot be opened because of a problem" after a crashed launch.
Its LaunchAgent has two QueueDirectories, `/var/db/PanicReporter` and `/var/db/DiagnosticsReporter`: launchd
starts it while either holds an entry, and the entry stays until someone answers. On cmux8s a panic queued on
2026-09-25 sat over UI tests for two days, and the cmux e2e action's kill only made launchd start it again with
the same dialog about two minutes later. So at every job start on macOS the hook empties both queues (they are
world-writable), removes the unanswered `.contents.*` summary a queued panic points at directly in
`/Library/Logs/DiagnosticReports`, and then closes Diagnostics Reporter. The full panic and crash reports stay.
A symlinked entry is removed, never followed.

**Never store credentials as the runner user on a PR mini** (`gh auth login`, `git credential-osxkeychain`,
`security import`, Keychain Access). Without an explicit keychain they land in `cmux-ci`, and any later PR job
can copy that file and read them. Credentials belong on trusted or signing hosts.

## 2h0. Gateway and small runners are LaunchDaemons (ROLE_DAEMON)

Leo, 2026-11-23, after cmuxs-mac-mini-5 lost its login session at 15:40Z and all 17 of its runners went down:
"prevent these in the future across all". A `gui/<uid>` LaunchAgent ends with the login session. On every host,
gui ones included, `glaeda-cmux-runner` therefore installs a gateway runner (`gatewayRunners`,
`glaeda-gateway-xcode-*`) and a small runner (`smallRunners`, `glaeda-small-xcode-*`) as the `--headless` system
LaunchDaemon: `UserName` is the runner user, and the program is the root-owned supervisor. A logout leaves them
running. Their jobs need no Aqua session. Gateway jobs are thin cmux-ci clients. Small jobs are size,
web-validation, comment, guard-status, synthetic probes and `codesign --verify`, and none of them launches an app or a
simulator. Every other role stays a LaunchAgent: pool, root, side, fast, sim, std, gui, session, nightly, trusted and
dedicated runners. Their jobs need the console's Aqua session for `launchctl asuser`, simctl (a system daemon finds
no CoreSimulatorService), XCUITest and captures. A poolUser runner is also left out, because it has no sudo.
`GLAEDA_RUNNER_ROLE_DAEMON=0` stops new promotions, but a runner whose receipt already says headless stays headless.

A fleet mini's sudo asks for a password, and an apply has no tty. So the root part is one script,
`scripts/glaeda-runner-daemon-root`, which an origin runs through `fleet-sudo`:

1. `glaeda-cmux-runner-fleet --apply --hosts HOST` keeps each such runner as the LaunchAgent it is. It stages the
   daemon plist at `~/.local/state/glaeda/cmux-runner/instance-K/daemon.plist` and fails on a `root-step` action
   whose note ends with the command to run.
2. `{ echo 'set -- cmux K ...'; cat scripts/glaeda-runner-daemon-root; } | fleet-sudo HOST -f -` runs from an
   origin's glaeda checkout on main. It accepts a staged plist only when it is exactly that runner's daemon: the
   label, `UserName`, the supervisor with this runner's directory and logs, and a fixed key list with no
   `StandardOutPath` and nothing that runs as root. It then installs the plist and the supervisor as root and loads
   the daemon. It also writes `/etc/sudoers.d/glaeda-runner-daemons` (checked with `visudo -c`), which holds that
   label's exact `launchctl bootstrap/bootout/enable/print/kickstart system/<label>` commands and the plist's
   `rm -f`. A loaded daemon whose plist changed is reloaded only while its runner has no job.
3. The supervisor waits while the LaunchAgent's listener runs. The next apply boots that agent out only while the
   runner is idle, which it checks with its listeners frozen, and removes the agent plist. A busy runner drains
   instead, and the apply after the job moves it. When the daemon is not loaded yet, a relabel waits for the move.
4. Read back with `launchctl print system/com.teamleaderleo.glaeda.cmux-runner.K`. mini-health reads the daemon
   there and kickstarts it with `sudo -n`, which the drop-in allows.

After the root step, the installer can relabel and restart the runner without a password. A change to a daemon's
plist or to the supervisor needs the root step again; the apply keeps the running service and names the step. A
daemon plist names no log path, because launchd would open it as root in a directory the user can write. The
supervisor opens `~/Library/Logs/glaeda-cmux-runner-K.log` and `.err` itself, as the user. An uninstall follows the
receipt and removes the daemon with the drop-in's commands. A rollback to LaunchAgents is a
`GLAEDA_RUNNER_ROLE_DAEMON=0` apply after the daemon is booted out and its plist removed.

## 2h1. The gui and session runners run in the console session

Every runner's LaunchAgent has `SessionCreate` (its own security session) except the gui and session runners'.
Their jobs launch and drive apps in the console session (XCUITest, captures), and on macOS 27 LaunchServices can
stop mapping a `SessionCreate` session to the console's: from it `lsappinfo front` reads `[ NULL ]` and
`lsappinfo find bundleid=com.apple.finder` finds nothing while Finder runs, and xcodebuild dies launching the UI
test runner with `IDELaunchServicesLauncher.m:418 Assertion failed: childPID > 0` (cmuxs-mac-mini-3 and cmux8s,
2026-10-30: every UI job there failed so; a fresh LaunchAgent with `SessionCreate` could not see Finder, one without
it could, on the same mini). The session buys a GUI job no isolation: any job can bootstrap a LaunchAgent into
`gui/<uid>` and run in the console session anyway. A re-apply (or `glaeda-cmux-runner-fleet --apply`) rewrites the
plist, and the agent step restarts the runner only while it is idle. cmux's GUI activation preflight
(`scripts/ci/preflight-e2e-gui-activation.py`) fails such a runner in seconds with that cause named.

## 2h2. A fresh testmanagerd for each XCTest job

Every macOS XCTest run on a mini goes through the runner user's `/usr/libexec/testmanagerd`, a launchd agent
started on demand. On cmux7s (2026-09-25) it stopped half way through tearing down a control session. From
then on it accepted xcodebuild's control connections without creating the IDE session, and every XCTest
run there failed after about 7.5 minutes with `The test runner hung before establishing connection` (exit 65)
for ten hours. `launchctl kickstart` is refused under SIP, and the wedged daemon ignored SIGTERM.

- On PR runners (`--recycle-testmanagerd`, baked in beside `--test-keychain`), a job that takes the gui
  token stops the user's testmanagerd, and launchd starts a fresh one at the job's first test. It happens at
  job start for a job that holds the gui token from admission (gui and product jobs), and in `take-gui`
  for test-e2e's `build`, whose tests start after it. The admission line (or take-gui's stderr) ends with
  `testmanagerd: stopped pid N`, `killed pid N (it ignored SIGTERM)`, `not running` or `kept`.
- It is kept while any `xctest` or `xcodebuild test`/`test-without-building` runs on the mini. The gui
  token keeps the console-session XCTest jobs apart; this check covers the rest: `swift test` (xctest) in
  swift-package-tests and the light side lanes, the simulator jobs' xcodebuild, and guests.
- SIGTERM first; after 3 s, SIGKILL unless a test has started meanwhile (then it is kept for that run).
  Zombies count as gone. A daemon that outlives SIGKILL by 5 s refuses the job
  (`refused: testmanagerd: stuck: ...`) and frees its capacity, so the refusal rescue runs it elsewhere.
  `glaeda-fleet-status` reports such refusals as `jobs.testmanagerd_stuck`; a person decides on a logout
  or reboot.
- The simulators' own testmanagerd (under the iOS runtime root) is never touched.

## 2i. Seeds over the LAN from the trusted seeder

`glaeda-seed-prefetch` (the 5-minute seed-prefetch LaunchAgent) asks the trusted seeder for main's
nearest seed over the LAN before it runs cmux's R2 prefetch. The seeder (cmux15, trusted-only, main pushes
only) keeps every seed it builds or adopts (`CI_SEED_KEEP_LOCAL_RUNNERS`, `seed_derived_data.py keep`) as
extracted DerivedData under its per-root seed caches. Measured 2026-09-25, cmux15 to a PR mini on the LAN:
one 9.0 GB seed as `tar | zstd -1 -T0` is 2.3 GB and took 25.5 s; plain tar took 77.6 s. From R2 a mini
takes 190 to 280 s.

- **Only cmux15 serves.** cmuxs-mac-mini-6 builds PR code as the same user, so its seeds may be tainted;
  `glaeda-seed-lan` refuses it as a seeder, and `glaeda-seed-serve` refuses every request unless the host's
  glaeda runner receipt names a trusted ref. If cmux15 joins the PR pool, run `glaeda-seed-lan remove`
  first.
- **One-way.** Each mini's own key is authorized on the seeder only as
  `restrict,from="172.20.20.0/22",command="/usr/bin/python3 -I ~/.local/libexec/glaeda-seed-serve"`: no shell,
  pty or forwarding. The forced command reads the request (`seed-v1 CODEC KEY...`), accepts only keys that
  match the seed key pattern (no path, no option), looks each up as a real directory holding the seed
  manifest, and streams the first it keeps. Nothing a mini sends is written anywhere except the serve log.
  The key on a PR mini is readable by PR jobs; all it grants is reading seeds that are public in R2
  anyway, from the LAN, two at a time.
- **Seeder load, against a hostile client.** One request at a time per client address, at most four
  requests in flight (further ones get `busy` at once), at most two streaming (60 s wait for a slot),
  each cut off after 180 s however slowly the client reads; nice 10 and utility disk I/O. The forced
  command runs `python3 -I` (no user site-packages or PYTHON* variables).
- **Mini load.** The stream spools to a file at line rate (2.3 GB in ~25 s), so the seeder's slot frees at
  once; only the extraction is paced beside a job, to 64 MiB/s (about 140 s for a seed). Pacing the stream
  itself held the slot 140 to 180 s, so the 180 s serve limit cut streams off (ssh exit 255, "Truncated tar
  archive") and other minis got `busy` (cmuxterm-hq#658, 2026-09-28: 4 of 10 LAN fetches succeeded).
- **Retries.** A `busy` answer is asked again after 15 to 45 s, and a cut stream or one that fails
  `zstd -t` after 2 to 8 s, up to 4 attempts inside 900 s. The record's `lan.attempts` counts them.
- **R2 pacing.** The R2 fetch after the LAN step used a fixed 3 MB/s whenever a job existed, which on
  2026-09-28 was every fetch (p50 766 s). Its Governor now reads the mini's inbound bytes on `en*` each
  second, subtracts the download's own, and pauses the download's process group only while a job is
  running, that job's traffic was over 512 KiB/s in the last 15 s, and the download is ahead of 3 MiB/s.
  A compiling or testing job leaves the link to the download. The record's `paced` has `hot_seconds`,
  `paused_seconds` and `peak_job_bps`.
- **Remaining exposure.** A PR job on a mini can rewrite `~/.config/glaeda/seed-lan/config.json` and
  `known_hosts` (same user), pointing that mini's LAN step at another host. That host could only feed
  that mini a seed, which a PR job there can already write directly; the seeder and other minis are
  unaffected. A follow-up could have `glaeda-mini-fleet check` hash both files.
- **Integrity.** The spooled stream must end with ssh exit 0 and pass `zstd -t` (every frame carries an
  XXH64 checksum of its content). The mini then extracts into `seeds/.lan-<pid>/x`, requires exactly one top-level directory
  named by the requested key with `cmux-seed-input-mtimes.json`, caps the stream at 16 GiB, and renames it
  into place. Any failure removes the staging directory. R2's prefetch then runs unchanged: it finds the
  seed already kept (and prunes), or downloads a nearer one. A miss or any error is today's behaviour.
- **Local Network Privacy.** A LaunchAgent whose program is not Apple's cannot reach LAN addresses, and
  neither can its children: a Homebrew python3 agent and its `/usr/bin/ssh` got "No route to host", while
  a `/usr/bin/python3` agent connected (2026-09-25, `launchctl submit` probe on cmux12s). So
  glaeda-mini-setup runs the seed-prefetch agent with `/usr/bin/python3`, and the client uses
  `/usr/bin/ssh` and `/usr/bin/tar` (plus Homebrew zstd to decompress a pipe). The tailnet address of
  cmux15 was not reachable from the PR minis, so the config lists LAN addresses. On macOS 27 a
  `/usr/bin/python3` job program is refused too: with `xcode-select` on an Xcode the shim runs Xcode's
  python3, which is not a platform binary, and from 2026-10-09 every PR mini fell back to R2. A `/bin/sh`
  parent that stays the job's process fixes it (`launchctl submit` probes on cmux14, macOS 27.0.1,
  2026-10-19: `/usr/bin/python3` -> `/usr/bin/ssh` "No route to host"; `/bin/sh` -> `/usr/bin/python3` ->
  `/usr/bin/ssh` answered). So the agent's program is `LAN_PARENT` in glaeda-mini-setup: `/bin/sh`, which
  forwards TERM to the python3 and waits for it.

Set up, from a checkout at `origin/main` on the operator Mac (plan first, then `--apply`):

```bash
scripts/glaeda-seed-lan install --seeder cmux15 --address 172.20.21.202 --address cmux15.local HOST...
scripts/glaeda-seed-lan install --seeder cmux15 --address 172.20.21.202 --address cmux15.local HOST... --apply
```

It installs the serve script on the seeder, makes each mini's key in `~/.config/glaeda/seed-lan/`, pins the
seeder's host key (read over the operator's own SSH session), authorizes the keys, and pings from each
mini. Add the printed `manifest_keys` to `~/.config/glaeda/mini-fleet.json` (cmux15's authorized_keys
policy is exclusive). Verify under launchd, not an SSH shell, on one mini:

```bash
launchctl kickstart -k gui/$(id -u)/com.teamleaderleo.glaeda.seed-prefetch
tail -n 1 ~/Library/Logs/glaeda-seed-prefetch.jsonl   # results.<root>.lan: fetched true, or its reason
```

A `lan.reason` with "No route to host" means the agent is not yet running `/usr/bin/python3` under the
`/bin/sh` parent (glaeda-update rewrites the plist within the hour). On the seeder, `~/.local/state/glaeda/seed-serve/serve.jsonl` records
each request. Roll back with `scripts/glaeda-seed-lan remove --seeder cmux15 [HOST...] --apply`: without a
config a mini skips the LAN step.

## 2i2. The seed archive on cmux-lawrence

cmuxterm-hq#821. cmux15 keeps only its recent seeds, and it is the only writer of the minis' j14 seeds. So
before the archive, 189 of 195 LAN requests from cmux12s missed there, and the other minis fetched every
seed from R2. That took 108-158 s idle and up to 760 s paced beside a job, one download per mini per seed.

cmux-lawrence runs no jobs and has TBs of SSD. It keeps every seed cmux15 keeps, and the PR minis read from it:

- **Fill.** The `glaeda-seed-archive` system LaunchDaemon (`/Library/LaunchDaemons`, `UserName` the archive user, installed
  by `glaeda-seed-archive install --apply` through `sudo -n`, which also boots out and removes the old gui/UID agent; a
  login-session agent died with the 2026-11-20 reboot) runs every 15 seconds as `/bin/sh` running `/usr/bin/python3`
  (`LAN_PARENT`), so Local Network Privacy lets its `/usr/bin/ssh` through. Lawrence is a seed-lan client of cmux15. Each run asks for
  `seed-list-v1` and streams every seed the archive lacks, newest first, so a seed is here about a minute
  after cmux15 keeps it. At every 5 minutes, PR minis that prefetched in between missed here and fell back
  to R2. Runs that fetch and prune nothing are not logged.
- **Storage.** Each seed is kept as `/Volumes/glaeda-seed-archive/seeds/<KEY>.tar.zst`: the zstd stream
  exactly as cmux15 sent it, about 2.1-2.4 GB against 9 GB unpacked, so serving it is a read. The volume is
  an APFS sparse bundle on the ExFAT T5 EVO (`glaeda-seed-archive.sparsebundle`, attached by each run; on the
  X10 Pro until 2026-11-27, when that disk failed reads at more LBAs each hour).
  macOS privacy lets a launchd job write into an attached image but not onto the external disk itself. The filler checks every file before renaming it into place: all entries
  under `KEY/`, and the seed manifest present. A seed whose entry reads EIO is renamed to `.corrupt-<name>` (never
  deleted or repaired) and reported as `unreadable` in the run record; the run goes on. The image is unencrypted, so
  attaching it needs no GUI session or keychain.
- **Prune.** Oldest use first, while the archive holds more than 800 GiB or the disk has less than 300 GiB
  free. Serving a seed touches it.
- **Serving.** `glaeda-seed-serve --role archive` refuses everything on a host that has a glaeda runner
  receipt.
- **Evicting against it.** On a PR mini whose seeder is the archive, each applied `glaeda-seed-prefetch` run
  first asks the archive for `seed-list-v1` (30 s at most) and writes the answer to
  `/Users/Shared/cmux-build-fleet/ci/.prefetch/archive-seeds.json`. glaeda-disk runs off the LAN, so it reads
  that file, ignoring it after 30 minutes. A local seed the archive lists goes without waiting out its idle
  window, and a later miss streams it back from the archive. The newest two seeds of each root stay. An unlisted
  seed keeps its window. A PR mini never uploads a seed: the archive takes bytes only from the trusted seeder.
  On cmux15, glaeda-disk reads the same thing from its serve log (the filler's lists). That is why a PR mini asks
  only a seeder named in `ARCHIVE_SEEDERS`.

```sh
# the archive as a client of the trusted seeder
scripts/glaeda-seed-lan install --seeder cmux15 --address 172.20.21.202 cmux-lawrence --apply
# the PR minis read from the archive (replaces their seeder config)
scripts/glaeda-seed-lan install --seeder cmux-lawrence --role archive --user cmux-lawrence \
  --address 172.20.21.158 HOST... --apply
# on cmux-lawrence, over SSH: copy glaeda-seed-archive and glaeda-seed-prefetch to ~/.local/libexec, then
# (creates and attaches the image, loads the LaunchAgent)
~/.local/libexec/glaeda-seed-archive install --apply
```

The hq command `fleet seed-archive` runs all three. The fill log is
`~/Library/Logs/glaeda-seed-archive.jsonl` on cmux-lawrence, and the serve log is
`~/.local/state/glaeda/seed-serve/serve.jsonl`. A miss there records the wanted key.

Roll back by pointing the minis at cmux15 again (`install --seeder cmux15 ...`). The archive can stay; it
is regenerable.

## 2j. Compiled products over the LAN between PR minis

A consumer of the app-host test product (the shards, E2E) downloads ~650-830 MB from GitHub in about
130 s even when another mini already holds the same object in its node-local product cache
(`/Users/Shared/cmux-build-fleet/node-products`). On 2026-09-25 a 648 MB object moved cmux14 to cmux15
over the LAN, including sha256 on arrival, in 5.9 s (~110 MB/s).

- **Serve.** Every PR mini runs `glaeda-seed-serve --role product` as the forced command of a mesh key
  that each other PR mini holds. It answers `product-has-v1 SHA256` and `product-v1 SHA256`, where SHA256
  is the archive digest (metadata `object_digest`). It serves only real `objects/<xx>/<key>/` entries
  with cmux's current metadata schema, a size up to 20 GiB, and a regular `object.tar.gz` of exactly that
  size. It uses the same per-client, queue, slot and 180 s limits as seeds. It never answers seed verbs,
  and the seeder key never answers product verbs.
- **Trust.** Any PR mini may serve, and a PR job on the serving mini can write its cache, so the server
  is not trusted at all. `glaeda-lan-fetch` hashes the bytes as they arrive, compares them with the digest
  GitHub recorded for the artifact (passed by cmux CI), and only then links the file to DEST. cmux then
  checks the digest again and runs its canonical restore validation.
- **Lookup.** `glaeda-lan-fetch` asks every peer `product-has-v1` at once and transfers from the first
  that answers `has`, trying a second one if that transfer fails. A slow or stalled peer then delays only
  a miss (at most 10 s per lookup), never a hit, and the least-loaded holder tends to answer first.
- **Local Network Privacy.** A CI step cannot reach the LAN itself. Every process with a non-Apple
  ancestor in its launchd job is refused (probes 2026-09-25: `/bin/bash` -> Homebrew python3 ->
  `/usr/bin/nc` got "No route to host"; `/bin/bash` -> `/usr/bin/python3` connected), and a runner job
  descends from the listener gate's `~/.local/bin/python3` and `Runner.Listener`. So `glaeda-lan-fetch
  product` hands the request to the `lan-fetch` LaunchAgent (program `/bin/sh` running `/usr/bin/python3 -I`;
  see Local Network Privacy under the seed LAN path for macOS 27) over a Unix
  socket in `~/.local/state/glaeda/lan-fetch/` (0700). The broker makes the ssh connections.
- **Helper.** cmux calls `/Library/Application Support/glaeda/bin/glaeda-lan-fetch` only when the file and
  every directory above it are root-owned and not group- or other-writable, so a PR job can neither rewrite
  nor rename it. That rules out `/Users/Shared/cmux-build-fleet/bin`, which belongs to the fleet user.
  glaeda-mini-setup installs `~/.local/bin/glaeda-lan-fetch` and prints the sudo step for the root-owned
  copy until it is current. cmux runs the helper with a minimal environment (no tokens).

Set up, from the operator Mac (plan, then `--apply`):

```bash
scripts/glaeda-seed-lan mesh cmux7s-mac-mini cmux8s-mac-mini ... cmuxs-mac-mini-5
scripts/glaeda-seed-lan mesh cmux7s-mac-mini cmux8s-mac-mini ... cmuxs-mac-mini-5 --apply
```

LAN addresses come from `ipconfig getifaddr en0` on each host (override with `--address HOST=IP`). Add
the printed `manifest_keys` to each host's authorized_keys policy in `~/.config/glaeda/mini-fleet.json`.
Then install the root-owned helper on every mesh host by hand, as root, from an admin account other than
cmux or at the console. Do it again whenever glaeda-mini-setup prints the step (the helper changed).
Never pipe a sudo password through the cmux account: its login shell runs files a PR job can write
(`~/.zshenv`), so they could read it. `helper-install` never runs sudo. It checks each host's copy and
directory chain, and with `--apply` it writes the root script and prints the commands:

```bash
scripts/glaeda-seed-lan helper-install cmux7s-mac-mini ... cmuxs-mac-mini-5                     # state per host
scripts/glaeda-seed-lan helper-install cmux7s-mac-mini ... cmuxs-mac-mini-5 --admin ADMIN --apply  # script + commands
# for each host, as printed:
scp ~/.local/state/glaeda/seed-lan/glaeda-lan-fetch-install-<sha>.sh ADMIN@HOST:
ssh -t ADMIN@HOST 'shasum -a 256 glaeda-lan-fetch-install-<sha>.sh && sudo /bin/bash glaeda-lan-fetch-install-<sha>.sh; rm -f glaeda-lan-fetch-install-<sha>.sh'
```

The script carries this checkout's helper and its sha256, never the mini's user-writable copy. It fails
closed unless every existing component of `/Library/Application Support/glaeda/bin/glaeda-lan-fetch`,
from `/` down, is a non-symlink owned by root without group or other write. It creates only missing
directories (root:wheel 0755) and installs through a temporary file whose sha256 must match, then a
rename. It holds a lock directory with its pid: a live holder under 10 minutes old means BUSY, and a
dead or older one is taken over. Rerun `helper-install` without `--apply` afterwards: every host
should be `current`.

Check it on a mini with any digest a peer holds:
`"/Library/Application Support/glaeda/bin/glaeda-lan-fetch" product SHA256 /tmp/x.tar.gz` (the record says
`"via": "broker"`), then remove `/tmp/x.tar.gz`. Remove the mesh with
`scripts/glaeda-seed-lan mesh-remove HOST... --apply`.

## 2k. Idle catch-up: build main into a far root while the mini is idle

A root's kept build is the last pull request's, merged onto a main that has moved on since. After a quiet
spell every root is far from main's head, and the next admission recompiles main's drift as well as its own
diff (warm-distance tiers: near compiles in about 140 s, rebuild about 400 s, cmux
`scripts/ci/warm-distance-model.json`). On 2026-09-26 at 04:00Z, 19 of 22 roots on 12 minis were
rebuild-tier from main's head, and each mini had sat fully idle 17 to 33% of the previous six hours
(`~/Library/Logs/glaeda-cmux-jobs.jsonl`).

`glaeda-idle-warm` (the 5-minute idle-warm LaunchAgent from glaeda-mini-setup) closes that gap:

- **When.** No Runner.Worker or xcodebuild, no job started or ended for 3 minutes (`IDLE_S`), 1-minute load under
  0.25 per core, thermal pressure nominal, at least 136 GiB free (the 100 GiB admission floor plus a cold
  compile), no reservation, no fleet build holding or waiting for the host lock. Never on cmux-mac-mini (hostname cmuxs-Mac-mini-5, the production
  iOS soak box) or Lawrence's machines, never next to a trusted-only runner (a seeder), and only on
  capacity-mode runners. `touch ~/.config/glaeda/idle-warm.disabled` stops it on one mini.
- **Which root.** The hook's own prediction (`warm_root_costs`) of each root's compile for main's head, from
  the seed prefetch's mirror and the job-written model: a rebuild root first, then far, then one it could not
  compare, then one with no kept build (a cold build), skipping any already built or tried for that head. When the hook can compare no root at all (every kept stamp predates the fields it reads, as on the light
  minis after a quiet spell), every root counts as one it could not compare, so one catch-up per root re-stamps it. Three failed builds in a row pause it for six hours.
- **How.** It loads the hook the runners run (from their `glaeda-hooks/`) and refuses if that hook predates
  the yield below, so a rollout in either order is safe. Under `capacity/admission.lock` it takes the root's
  token, a persistent-dd token and a compile's units, with the host lock shared, writes
  `capacity/idle-warm.json` (its pid and those names), and lets the admission lock go. Then cmux's
  `scripts/ci/owned_catch_up.sh`, run from a clean checkout of main's head kept under `ci/.catch-up/cmux` (a shallow, blobless
  clone that
  borrows the objects of the mini's git mirror, `git/cmux.git`, so it keeps no copy of them; the seed prefetch's
  `ci/.prefetch/cmux.git` borrows them the same way),
  runs the steps of a main dispatch's compile admission (check, prefer against kept seeds, adopt, record,
  compile, keep with main's head as `merged_onto`, save). Logs: `ci/.catch-up/logs/`, one line per run in
  `~/Library/Logs/glaeda-idle-warm.jsonl`.
- **Jobs and fleet builds come first.** Every admission (`take_capacity`, under admission.lock) sends the
  catch-up SIGTERM and waits up to 5 s for it to exit, then SIGKILLs it. The catch-up leads its own process
  group and its build runs in it, so one `killpg` ends both and the kernel drops the locks with the last fd;
  the hook kills whatever is left of that group the moment the catch-up is gone, and launchd kills a
  LaunchAgent's group whenever it dies. The listener gate counts what the catch-up holds as free, never
  counts its shared host.lock as a fleet build waiting, stops it when a fleet build holds or waits for the
  host lock, and stops it instead of holding a runner off for load or heat. So a mini never stops listening
  or refuses a job because of it. A build killed with no job behind it counts as a failed try of that head,
  so shedding its load cannot loop. A kill at any step leaves the kept state as it was, or unstamped (the
  next job takes a seed); never a partial build marked warm. The holder file is trusted only while its pid is
  alive and its program is glaeda-idle-warm.
- **Trust.** The build is main's own code, run as the build user on a PR mini. Pull requests admitted to that
  root already share its kept state, so this adds no new boundary. No GitHub token reaches it.

Check one mini: `glaeda-idle-warm` (plan) says whether it would warm now and which root, or why not.

**Idle UI fuzzing (a preemptible lane).** The idle-fuzz LaunchAgent (`glaeda-idle-warm --apply --fuzz`, every
minute, from glaeda-mini-setup, so it ships with glaeda OTA) runs cmux's UI fuzzer on every mini with glaeda
runners, except NEVER_HOSTS (cmux-mac-mini, Lawrence's machines) and a mini with
`~/.config/glaeda/idle-fuzz.disabled`. It is not part of the catch-up: it runs at nice 10 beside compiles and
catch-ups, and holds no capacity unit, root or token, so no admission waits for it or refuses because of it.

- **Starts** when this user owns an unlocked console, no job holds the gui token or asks for it (a take-gui
  step), no Xcode test and no other cmux DEV app runs, the host has no reservation (someone dogfooding there),
  and free disk is at least the runners' floor plus 20 GiB (the manifest's `defaults.disk.job_growth_gib`). The
  floor is the highest `--min-free-gib` of this mini's job-started hooks, else 30 GiB, the fleet's
  `defaults.disk.min_free_gib`, so the fuzzer starts at 50 GiB free on today's fleet. While it runs, it stops (as
  for a gui job) once free disk drops below the floor plus 10 GiB, so it is never why a job is refused for disk.
  It clones the newest main build a root keeps into
  `fuzz/builds/<sha>` (APFS `cp -c`, no root token: the copy counts only if the root's stamp is unchanged after
  it) and exports the fuzzer at that
  commit (`git archive` of `scripts/fuzz` and `dogfood/fuzz` from the catch-up checkout or the seed mirror) into
  `fuzz/engines/<sha>`, since a catch-up may check out a newer main meanwhile. It fuzzes for up to 10 minutes
  and minimizes up to two failures, 26 minutes at most; runs land in `/Users/Shared/cmux-build-fleet/fuzz/runs`.
- **Stops** the moment a job wants the console. It names its pid in `capacity/idle-fuzz.json` (the hook's
  FUZZ_HOLDER); a job whose admission takes the gui token, or a step running take-gui, stops it first with SIGTERM,
  which kills its process group, the app included (the app is the fuzzer's child), within the hook's 5 s yield.
  The lane also watches for itself every 0.25 s (gui token, reservation) and every second (process list: an
  Xcode test, a take-gui, another cmux DEV app), so a runner whose hook predates FUZZ_HOLDER loses it too.
  A compile's admission leaves it alone.

- **Replays for the collector, on trusted-only minis only.** cmuxterm-hq's `build-fleet/fuzz/collect.py` files a
  finding only once it reproduces on a replay it asked for, since the build user (and so any pull request job)
  can write a finding. Its `mini-serve.sh` leaves a request in `fuzz/replays/req.XXXX/`: the collector's own
  `replay.py`, its own copy of the fuzzer and the checked repro steps. On a PR mini that proves nothing (a job
  there can rewrite the request, the kept build and the answer), so only a mini whose runners are trusted-only
  (2e, main pushes only) replays, and it never fuzzes. There the lane runs the oldest
  request (up to 5 minutes) against the newest main build, with the same start rules, holder and preemption and
  no disk floor, then writes `.done`; a job that stops it leaves the request for the next tick. A PR mini
  removes `fuzz/replays`. Requests older than a day are removed.

`glaeda-idle-warm --fuzz` prints whether it would run now (fuzz, or which replay), or why not; `--apply --fuzz`
runs it. The collector files the findings as cmux issues.

## 2l. Mini health: heal what the runner user can, report the rest

`glaeda-mini-health` (the 2-minute mini-health LaunchAgent from glaeda-mini-setup, a no-op without glaeda
runners) looks for what stopped runner minis on 2026-09-25 and 26 without anything noticing:

| Finding | Heal |
|---|---|
| `console_locked`, `console_no_user` | none: root and a reboot (the hook already refuses GUI jobs there, #1286) |
| `autologin_locks` (loginwindow `autoLoginUserScreenLocked`), `display_sleep` | none: root |
| `testmanagerd_wedged`: the newest session line of this user's testmanagerd is `XCIDESession is responsible for cleaning up its socket`, 90 s old, nothing after it | the hook's `recycle_testmanagerd` (#1281) while no test runs; a hook without it gets the finding only |
| `tailscale_down`: a BackendState other than `Running`, two runs in a row | `tailscale up` when Stopped, else `scutil --nc stop/start` of the Tailscale VPN service; a standalone tailscaled or a logged-out node is reported only. A capture-only mini (no glaeda runner) is checked too and gets only the `tailscale up` when Stopped (cmux-mac-mini, 2026-11-17, stayed Stopped after a power loss until a person ran it); a stuck Starting and a `tailscale_no_route` there are reported only |
| `tailscale_no_route`: BackendState `Running`, but `route -n get 100.100.100.100` leaves by a non-utun interface (the tailnet route is gone), two runs in a row | a restart of Tailscale (never a config, auth or flag change), only on an idle CI runner mini the fleet registry opted in, at most once every 6 h per mini (below); elsewhere reported only |
| `tailscale_cli_missing`: a host with runner LaunchAgents has neither `/usr/local/bin/tailscale` (standalone) nor the Tailscale app's CLI | reported only (warn): the tunnel is not checked, so it is not counted healthy |
| `sandboxd_wedged`: the root daemon-heal's sandbox probe hangs again on a mini it already rebooted for that within 7 days | none: a person (an error that ci-dash keeps as an HQ fleet-alert issue). The first time, the root daemon-heal reboots the idle mini itself (below) |
| `tailscale_probe_error`: the Tailscale CLI gave no BackendState (timeout, error, no JSON), or `route -n get 100.100.100.100` named no interface | reported only: the check could not look, so the tunnel is not judged down |
| `maxfiles_low:launchd`, `maxfiles_low:<agent>`: on a runner host, launchd's soft open-files limit (`launchctl limit maxfiles`) or a runner LaunchAgent's `SoftResourceLimits` `NumberOfFiles` is under 10240 (macOS's stock is 256; cmux24, 2026-11-29: the shutdown monitor, `/usr/sbin/spindump` (the system LaunchDaemon `com.apple.spindump`, which sets no limit of its own and so is covered by launchd's limit, not a runner plist), logged `Unable to spawn heap: 24 (Too many open files)` for every process it sampled, so the reboot that killed a job mid-step left no diagnosis) | reported only (error): launchd's is root's, raised at each boot by the fleet op `maxfiles-floor`; a runner LaunchAgent's is written by `glaeda-cmux-runner --apply` (`RUNNER_NOFILE`). A runner LaunchDaemon's plist stays the root step's and inherits launchd's limit |
| `maxfiles_low:spindump`: launchd's limit is at the floor, but the running `spindump` (the shutdown monitor) started before the raise the fleet op stamps in `/var/run/maxfiles-floor.raised`, or that stamp is missing; a running process keeps the limit it started with, and its own rlimit is root's to read | reported only (error): root's `launchctl kickstart -k system/com.apple.spindump`, which the fleet op `maxfiles-floor` runs after each raise |
| `runner_stopped:<agent>`: a runner LaunchAgent loaded but not running, two runs in a row | `launchctl kickstart` (nothing runs in it, so no job is cut) |
| `runner_unloaded:<agent>` (not one `cmux_mini_fix.sh` holds) | none: `glaeda-cmux-runner-fleet --apply` |
| `node_ineligible`: the runner hook's eligibility check, for the fleet class its job-started hook requires, refuses (for example the class receipt's staged generation is gone) | none: restage the generation or re-enroll ([enrollment](CMUX_FLEET_ENROLLMENT.md)) |
| `toolchain_mismatch`: in the env the runner gives its jobs, xcrun resolves an SDK outside the job-started hook's `--toolchain-xcode`, a swiftc of another Swift than that Xcode's, a newer-major SDK, a cmux tool `xcrun --find` cannot find, or a python3 (PATH's or the `/usr/bin/python3` shim) that does not start (Command Line Tools past the pool Xcode, cmux21 2026-10-21) | none: root moves `/Library/Developer/CommandLineTools` aside or `xcode-select -s` the pool Xcode; the next look admits the host |

A heal runs at most every 10 minutes and 3 times a day per finding (a heal that worked but did not last counts),
then the finding reads `impossible`. The report,
`~/.local/state/glaeda/mini-health/health.json` (`glaeda-mini-health/v1`: each finding's id, severity, first
sighting, evidence, `auto_fix` pending or impossible, and the heals of the last day), is what ci-dash's probe
reads; ci-dash's Health section names the operator command for the rest. `glaeda-mini-health` alone prints
the report without healing; `touch ~/.config/glaeda/mini-health.disabled` keeps it reporting but stops heals.

**`tailscale_no_route`'s restart** (Leo, 2026-10-21) has its own gates instead of the 10-minute, 3-a-day rule,
all of them failing closed (`heal_tailscale_route` in the script):

1. **An opted-in CI runner mini only.** Which hosts may restart is declared in leo-workspace's
   `machines/fleet-registry.json`, not in glaeda: the registry side writes
   `~/.config/glaeda/tailscale-self-heal.json`
   (`{"schema": "glaeda-tailscale-self-heal/v1", "host": "<registry name>", "source": "fleet-registry.json"}`)
   on each host it allows, and nothing in glaeda writes it. The file must exist, parse, carry that schema and
   name one of the names the host goes by (hostname, LocalHostName, ComputerName, update.json's `host`, the
   tailnet name); missing, unreadable or another host's refuses. On top of it, glaeda's own facts: registered
   glaeda runners (`actions-runner-glaeda*` with `.runner` and `glaeda-hooks`), `~/.config/glaeda/update.json`
   setupArgs without `--hygiene-only`, `--gh-only` or `--headless` and with no role but `fleet-mini`, and
   mini-setup's receipt role `fleet-mini`. A name holding "lawrence" (cmux-lawrence) refuses whatever the
   opt-in says. A name (the tailnet name from `tailscale status --json` included) or fact that cannot be read
   refuses.
2. **Persistent.** The two-runs rule has reported it; by hand (no `--apply`) it never restarts. A run whose CLI
   gave no BackendState, or whose `route -n get` named no interface (`tailscale_probe_error`), did not look at
   the route, so it keeps the count as it was: it neither adds a run nor starts the count again. Only a run that
   sees the route on the tunnel does that.
3. **Idle.** glaeda-disk's `host_busy` (the gate glaeda-idle-repair uses: no Runner.Worker or build, no
   dev-build worker job, no reservation, the host lock free) says idle. Then it takes
   `/Users/Shared/cmux-build-fleet/host.lock` exclusively, as with-host-lock and a fleet build do, so the runner
   hook admits no job and idle listeners stop listening for the restart and its re-check (about 35 s), and
   rechecks that no Runner.Worker or build started meanwhile. A job dispatched to a listener in that window is
   refused by job-started (and re-run elsewhere), as during any fleet build.
   **A mini that is never idle drains** (cmuxs-mac-mini-5, 2026-10-26: 12 runners, never idle, off the tailnet for
   16 h). Once the finding has waited `TAILSCALE_DRAIN_AFTER_S` (1 h) for an idle mini, mini-health writes a
   `glaeda-reservation/v1` marker owned by `glaeda-mini-health` to `/Users/Shared/cmux-build-fleet/reservation.json`
   (under glaeda-mini-fleet's `.reservation.lock`, never over another marker, and only after `tailscale-drain.json` is written, so a cap can always be recorded; removal is under the same lock and only while the file still holds the bytes this pass read, so a reserve made meanwhile, or another pass's drain, is never removed): job-started refuses new jobs fast and the listener gate stops idle listeners, so
   GitHub hands the work to other runners. While draining, idle means no Runner.Worker, build or `jobs/` entry (the
   marker is ours); then the restart runs under the host lock as above and the marker goes, fixed or not. The drain
   is capped at `TAILSCALE_DRAIN_MAX_S` (2 h, beyond 284 of the 303 `timeout-minutes` in cmux's workflows): past
   it the marker goes, the finding is `impossible` naming what still runs, and no drain starts for 6 h
   (`tailscale-drain.json` beside STATE). The marker's own `until` is the cap plus 10 minutes, so a mini-health that
   stops leaves no hold. No drain on a host the fleet reservation list holds (glaeda-disk `host_reservation`,
   `config/fleet-reservations.json`: cmux16-24 until 2026-10-28) or that cannot say (fail closed), and none by
   hand. The marker also goes when the route is seen on the tunnel or a gate (kill switch, opt-in, window, an unwritable restart state) refuses; a run that cannot judge the route keeps it, but the cap and the kill switches still end it.
   A Tailscale CLI that times out under load no longer hides the finding: when `route -n get` still names a
   non-utun interface, the run counts as `tailscale_no_route`; after the restart a CLI with no answer is judged on
   the route alone.
4. **Once per 6 h per mini, 3 failures and it stops.** `~/.local/state/glaeda/mini-health/tailscale-restart.json`
   records the attempt, counted as failed, before the restart runs, so a crash mid-restart still counts; an
   unreadable file refuses. After 3 failed restarts in a row (`failures`) it restarts no more until a run sees the
   route on the tunnel again, which resets the count (as does a restart that fixed it).
5. **The flavor's restart, nothing else.** The Tailscale app (App Store or the System Extension build):
   `scutil --nc stop` and `start` of its VPN service, as this user (what `tailscale_down`'s heal already does).
   A standalone tailscaled: `sudo -n /bin/launchctl kickstart -k system/com.tailscale.tailscaled`, only where
   sudoers allows exactly that without a password: `sudo -n -l` (which runs nothing) must list it, or `ALL`,
   under `NOPASSWD` for root as the last rule that matches it (a later password rule wins, as in sudoers; the
   exit code of `sudo -n -l <cmd>` is 0 for a rule that still asks for one, so it is not used). The runner
   user has no such rule by default, so there it stays reported with the rule it needs:
   `<user> ALL=(root) NOPASSWD: /bin/launchctl kickstart -k system/com.tailscale.tailscaled`, which
   `glaeda-mini-fleet sudo-plan --sudoers` installs when the host's manifest lists `com.tailscale.tailscaled`
   under `launchd.running`. No `tailscale up`/`down`, `set`, login or flag change ever runs.
6. **Verified once.** One 30 s wait, then one re-check of BackendState and the route. Fixed is a heal in the
   report (`healed`); still broken stays a finding naming the result and the time the next restart is allowed.
   `auto_fix` is `pending` only for a short wait: the mini is busy or the host lock is held right now (for less
   than 6 h since the finding was first seen: a stranded host lock or a stuck `jobs/` entry then alerts), or the
   two-runs rule is not met yet. Whenever no restart is coming it is `impossible`, so ci-dash's health alert (an
   `impossible` error) reaches an operator: a restart that left the route broken or whose command failed (until
   the route is fixed), the 6 h window after a restart (the note names the next try), either kill switch, a host
   not opted in, a gate that cannot answer (no fleet dir; glaeda-disk's host gate or job patterns unreadable, or
   a reason its `host_busy_unreadable` marks as could-not-read: no process list, `jobs/`, the reservation or the
   host lock unreadable),
   or a restart state that cannot be read or written (a `last_attempt_at` that is not a finite time from 0 to 6 h
   past now is unreadable).
7. **Not with claude_route.** While `tailscale_down` or `tailscale_no_route` is seen, `claude_route` runs no
   `claude -p` (a probe through a broken tunnel hangs up to 60 s every run): a fresh cached answer stands, else
   it reports `not probed: the Tailscale tunnel is down`, so capture-host stays closed. It keeps no probe and
   reroutes nothing, so Claude's settings never change in the run that restarts Tailscale; the first run after
   the tunnel is back probes the route in use.
8. **Kill switch.** `touch ~/.config/glaeda/tailscale-restart-off`, or `GLAEDA_TAILSCALE_RESTART=off` in the
   agent's environment (as glaeda-disk's `disk-off`); `mini-health.disabled` stops it too.

**A wedged sandboxd's reboot** (fleet decision by claude-sr2 (coordinator), 2026-10-28), the root daemon-heal's
(section 2l2, `sandbox_pass` in `scripts/glaeda-daemon-heal`, policy `sandbox_probe` in
`config/macos-daemons.json`). Homebrew pours every bottle under `sandbox-exec`. A sandboxd whose
`com.apple.sandboxd.approval` queue waits forever on one tccd request hangs every sandboxed process that looks up
a denied mach service: brew sat 8 h in "Pouring" on austin-0 and austin-1 (2026-10-27). `launchctl kickstart -k
system/com.apple.sandboxd` is refused under SIP, even as root ("150: Operation not permitted while System
Integrity Protection is engaged"). A reboot clears it: on austin-0 (2026-10-28) the probe went from a hang to
0.5 s, and `git submodule status` went from 171 s to 0.6 s. The gates fail closed, like the Tailscale restart's:

1. **The same opted-in CI runner minis.** The fleet user's `~/.config/glaeda/tailscale-self-heal.json` (above)
   must name the mini. `fleet-registry.json` writes that file for the `ci-runner` role only, so AWS Macs,
   cmux-lawrence, the interactive Macs and `no_touch` hosts never have it. There is no host list in glaeda.
   On top of that: a fleet Mac (`/Library/Application Support/cmux-fleet-ops`, no `ec2-user`), no fleet
   reservation (`fleet-reservations.json`, for example cmux17-24 while theirs runs) or host-local
   `reservation.json` holding it, and no name that holds `lawrence`. It must also come back by itself:
   FileVault is off (`fdesetup isactive`; a guard reboot into the unlock screen kept a mini off the pool about
   21 h on 2026-10-25), and loginwindow has an `autoLoginUser` with `/etc/kcpassword`, so the runner user's
   LaunchAgents start again.
2. **Two failed probes, a few minutes apart.** The probe is an ad-hoc signed copy of `/bin/date` run under
   `(version 1)(deny mach-lookup)(allow default)` and killed at `slow_s` (5 s); a platform binary takes sandboxd's
   fast path and never hangs. It takes 0.08 to 0.5 s on a healthy mini. A probe that times out starts an
   episode; a second one at least `confirm_after_s` (4 min) and at most `confirm_within_s` (30 min) later
   confirms it. A probe that fails to run, or exits nonzero, is an error and never a reboot.
3. **Idle, under the host lock, rechecked right before.** It probes only with no `busy` process (Runner.Worker,
   xcodebuild, xctest, swift-build, swift-test). The reboot runs only while this pass holds two locks
   exclusively: the fleet `host.lock`, so no job is admitted, and `.reservation.lock`, the reservation writers'
   lock, so no reserve or release interleaves. Under both it re-reads the process list and every gate in 1
   right before the reboot. A `ps` that fails or lists nothing refuses. A job or reservation that arrived in
   the meantime wins, and a held lock waits for a later pass.
4. **Once a day, never twice in a week.** At most one reboot per `reboot_every_s` (24 h) per mini. If a mini would
   need a second within `repeat_window_s` (7 days), it is not rebooted: the report carries
   `sandbox.needs_operator`, glaeda-mini-health turns it into the `sandboxd_wedged` error, and ci-dash keeps
   that as an HQ `fleet-alert` issue (class `sandboxd_wedged` in cmuxterm-hq `build-fleet/alerts.json`). Every
   reboot attempt counts, including one that `shutdown` reported as failed or that timed out. The week must have
   passed by the clock and by the root pass's own count. That count adds each pass's step, capped at
   `2 * every_s` and never negative, so a clock jump cannot open the week early.
5. **Every action is logged.** These all go to `state/sandboxd-heal.jsonl` beside the root report: the first
   slow probe, the reboot (written and fsynced before `/sbin/shutdown -r now` runs), a failed reboot, the
   refused repeat (once per episode) and the first probe after a reboot (also under `healed`, as
   `sandboxd_wedged`). The 24 h and 7 day counts come from this file. A journal that cannot be read, a line
   without a finite time, or a journal that has lost a reboot the root state recorded all refuse the reboot,
   and none of them counts as "no reboots yet". Compaction keeps every reboot line. The pass's `sandbox` field in `state/report.json` says
   what it saw.
6. **Off** with `"enabled": false` in `sandbox_probe` (a release), like any policy change.

## 2l2. Root daemon-heal: one install, then it keeps itself current

`scripts/glaeda-daemon-heal` is a root LaunchDaemon (`com.teamleaderleo.glaeda.daemon-heal`) that restarts a
macOS system daemon stuck hot or bloated (fseventsd's swap filled cmuxs-mac-mini-6's disk, 2026-10-25). Its
desired state is `config/macos-daemons.json`. Root runs a root-owned snapshot of both under
`/Library/Application Support/glaeda/daemon-heal` with `/usr/bin/python3 -I`, never a file the runner user can
write.

That snapshot follows the stable release on its own. Every `release.every_s` an apply pass reads
`ota-channels/control.json` and `stable.json` from the first of `release.sources` that answers, over HTTPS
from github.com only. When the tag or the installed bytes differ, it downloads `release.json` (the SHA-256 must
match the channel), then `glaeda-hygiene-aarch64-apple-darwin.tar.gz` (the size and SHA-256 must match
`release.json`). It reads only `glaeda/scripts/glaeda-daemon-heal` and `glaeda/config/macos-daemons.json` from
the archive. The new pair is staged root-owned and must complete a plan pass of its own code against its own
policy before it replaces the snapshot. The next pass, two minutes later, runs it. When a policy changes
`every_s`, a detached `--install --apply --after-pid` reloads the LaunchDaemon after the pass that noticed it
exits. A paused control file stops it, as it stops glaeda-update. So a release that changes either file reaches
every installed mini with no hand step. `SelfUpdate` in `scripts/test-glaeda-daemon-heal.py` proves this with a
real staged run.

The one hand step is the first install, and a copy installed before this existed counts as one. With the
fleet sudo password (section 1), pin the hashes from the release commit, not from the mini's own copy:

```bash
gen=~/.local/state/glaeda/update/generations/<stable tag>/glaeda
sudo /usr/bin/python3 -I $gen/scripts/glaeda-daemon-heal --install --policy $gen/config/macos-daemons.json --apply \
  --expect-sha256 $(git show <its commit>:scripts/glaeda-daemon-heal | shasum -a 256) \
  --expect-policy-sha256 $(git show <its commit>:config/macos-daemons.json | shasum -a 256)
```

Its report (`state/report.json`, readable by anyone) records the tag it runs, the tag its channel wants, when it
last read the channel and the last error. `judge` in the script turns that report into `current`, `stale` or
`missing`:

- `missing`: not installed.
- `stale`: no pass within `report_stale_passes` passes, a copy from before self-update, more than
  `release.stale_s` behind its channel (for example a release whose plan pass failed), or no channel read for
  `release.stale_s`.
- `current`: none of these.

`glaeda-mini-health` reports a verdict other than `current` as `daemon_heal_stale`. Where `sudo -n` works it
reinstalls only when a reinstall can fix the verdict (`reinstall` in the verdict). It never reinstalls for a
channel the daemon cannot read, or for a release the daemon refused.

### Fleet ops scripts

The same root pass keeps the fleet's root ops scripts current. `config/fleet-ops.json` (`glaeda-fleet-ops/v1`)
is the third file of the snapshot and follows the release with the other two. For each op it holds the body,
pinned to its SHA-256 and to the source commit and path it came from (the source repository generates the file;
do not edit it by hand). Each pass reports every op's installed hash against its pin (`fleetOps` in
`state/report.json`). On an `--apply` pass by the root copy, a body that differs is replaced at
`/Library/Application Support/cmux-fleet-ops/NAME`, mode 0755, owned by root. Its LaunchDaemon `ai.manaflow.NAME`
(every `every_s`, logging to `/var/log/NAME.log`) is rewritten and reloaded only when it differs, and bootstrapped
when it is not loaded.

It acts only where all of the following hold. Otherwise it reports and changes nothing:

- macOS, with no `ec2-user` account (EC2 Macs are not fleet-ops hosts).
- `/Library/Application Support/cmux-fleet-ops` already exists, because a root install made it.
- The host is not reserved. The pass reads `~/.local/share/glaeda/fleet-reservations.json`
  (`glaeda-fleet-reservations/v1`) from the home of the user who owns `/Users/Shared/cmux-build-fleet`. A list that
  is missing or unreadable counts as reserved; one past its own `expires` is released, and holds only by an entry
  still live by its own `from`/`until`. So does an active entry naming this host
  (its machine name or the host in `~/.config/glaeda/update.json`, plus the list's aliases), and so does an active
  `/Users/Shared/cmux-build-fleet/reservation.json`. The list's writer refreshes it. Whatever these files say, the
  bytes installed are the pinned ones.

Only the release chain installs `fleet-ops.json`, and root acts only on a copy whose hash `installed.json`
records for its release. The host's `~/.config/glaeda/update.json` must name it; without that the pass holds too,
as it does for a reservation whose interval is reversed. A hand `--install` takes the script and the policy and drops
the snapshot's `fleet-ops.json`; the next pass restores it from the release. An op that this pass installed (listed
in the root-owned `state/fleet-ops-managed.json`) and that the file no longer lists is unloaded and removed.
Nothing it did not install is touched. A plist that does not load is removed, so the next pass tries again.

A release without the file is accepted. Its copy of the file is removed, and the ops already installed stay as
they are. A pair installed by a copy from before the file existed reads the file from its own release at the next
pass.

## 2m. Build mesh: the fleet index and kept state between PR minis

Compiled products (2j) are one object per build. The bigger saving is kept compile-admission state: a
pull request re-pushed onto a different mini starts cold there (PR 13504 cold-started on three minis on
2026-09-25) while another mini holds its previous build. The same mesh key and forced command carry two
more verbs, so no new server, port or GitHub call is involved:

- **`inventory-v1`** answers `glaeda-seed-serve 1 inventory SIZE` and SIZE bytes of JSON
  (`glaeda-lan-inventory/v1`): per canonical root, the stamp of the kept state (`derived-data` +
  `stamp.json` in `/Users/Shared/cmux-build-fleet/ci`, `ci/cmux-ci-<k>`, and each parked pull-request build
  `<store>/pr-builds/pr-<n>`) with its sha256, `kept_at` and size (Logs and Index.noindex left out, sizes
  cached per stamp), the cached product digests and the kept seed keys.
- **`state-v1 K SLOT STAMP CODEC`** streams `tar` (zstd -1 -T0 when both ends have zstd) of that kept state.
  The server first takes an APFS clone (`cp -cR`) and serves it only if the stamp bytes and the
  `derived-data` inode were the same before and after, so a job's `keep` racing it yields `miss`, never a
  torn tree. The clone is removed afterwards, and clones a killed serve left are swept by pid.
- **Fleet index.** The `lan-fetch` broker polls every peer's inventory every 60 s into
  `~/.local/state/glaeda/lan-fetch/fleet-index.json` (`glaeda-fleet-index/v1`); `glaeda-lan-fetch index`
  prints it. Readers (glaeda-cmux-runner-hook) never touch the network.
- **Pull.** `glaeda-lan-fetch state PEER K SLOT STAMP` (through the broker, Local Network Privacy) extracts
  into `ci/.lan-state-*`, requires the stamp it asked for, then swaps `derived-data` and `stamp.json` into
  root K's store the way cmux `keep` does. A state is only usable in the same canonical root (its
  fingerprint covers the root path), so a pull always goes root K to root K.
- **Trust.** Kept state has no recorded digest: a PR mini trusts it exactly as it trusts its own kept state,
  which any in-repo PR job there may have written (forks never run on the minis). The mesh is PR minis only,
  and the broker refuses to pull into a mini whose runner receipt names a trusted ref, so PR state never
  reaches the trusted seed chain (cmux15), and mini-6 is never in the mesh.

Link speed (2026-09-26, every mini): the M4 Pro minis have the built-in 1 GbE port (Broadcom 57762,
"Maximum Link Speed: 1 Gb/s", negotiated 1000baseT), not the 10 GbE option, and the Thunderbolt bridge is
inactive. So a kept state (8-12 GB on disk) moves in about 35-50 s through zstd, or ~90 s as plain tar.

## 2n. PREBUILD_RESERVE: the signer leaves room for one compile-only guest

Leo, 2026-11-25: "the publishing notarizing step, like that doesn't need to take over the entire machine ... give it relatively ample for its needs, reservations ... Just keep the train going like 24/7, constantly. And, making sure that like these asynchronous things, like they don't randomly wait each other forever and deadlock".

`nightly-next-one` (nightly.yml) is the one signing job in class `reserved`. When the reserve R is on and the mini has at least R+4 units, it takes `capacity_units - R` units plus every token an exclusive job takes (root, persistent-dd, gui, fast, gateway) plus a `reserve` token, and exports `GLAEDA_JOB_CLAIM=reserved` instead of `exclusive`. Every other signing job stays `exclusive` and takes the whole mini. R is read at each admission from `GLAEDA_PREBUILD_UNITS` or the fleet file `prebuild-units`; absent or 0 turns the feature off (the job is then exactly `exclusive`), and so does a mini under R+4 units, so a hook rollout changes nothing until R is set. RAM, when the ledger is on, splits the same way.

`nightly-next-prebuild` is class `prebuild-guest`: R units drawn from the units the reserved job left, one prebuild token, no root, persistent-dd or gui token and no signing key. The `reserve` token closes the mini: while a reserved job runs, every class except the guest is refused, so the spare units are only the guest's. A guest is also admitted on a mini where no job runs, and never beside another exclusive job.

No deadlock: the guest holds only units the signer does not need, so the signer is admitted beside a running guest and never waits for it or kills it. A guest waits at most PREBUILD_CAPACITY_WAIT_S (300 s) and is then refused, so it falls back to the in-job compile. PATCH: both waits are bounds on unleased capacity; the root fix is a per-run lease (a signer that declares its guest before admission), after which no bound is needed. A running guest can delay a different exclusive job by up to one compile (about 15 min).

## 3. Verify

```bash
scripts/glaeda-mini-setup --runner                       # every step "unchanged", verify ok
launchctl print gui/$(id -u)/com.teamleaderleo.glaeda.cmux-runner | head -20
gh api repos/manaflow-ai/cmux/actions/runners --jq '.runners[] | select(.name | endswith("-glaeda")) | {name, status, busy, labels: [.labels[].name]}'
tail -f ~/Library/Logs/glaeda-cmux-runner.log
```

Expect `status: "online"` and labels `self-hosted, macOS, ARM64, glaeda-mini`.

## 4. Route

**Fleet members (`--manifest`) route through cmux's PR pool picker**, which already sends jobs
to their pool labels (`CI_PR_POOL_OWNED`, `CI_OWNED_POOL_SLOTS`); nothing is set per runner,
and their plan prints no `MACOS_RUNNER_*` line. Setting those variables to `glaeda-mini`
would bypass the picker and send every PR job to the generic label. A trusted member
(section 2e) prints the nightly pair instead, with its rollback:

```bash
gh variable set CI_SEED_TRUSTED_POOL --body glaeda-trusted-std-xcode-26.6 --repo manaflow-ai/cmux
gh variable set CI_NIGHTLY_TRUSTED_RUNNER --body glaeda-runner-cmux15-glaeda --repo manaflow-ai/cmux
gh variable delete CI_NIGHTLY_TRUSTED_RUNNER --repo manaflow-ai/cmux   # rollback: nightly on Blacksmith
```

The rest of this section is for a single `--labels` runner outside the fleet. The plan
prints these; it never runs them. Start with one variable, watch a few jobs, then add
the rest:

```bash
gh variable set MACOS_RUNNER_15 --body glaeda-mini --repo manaflow-ai/cmux
gh variable set MACOS_RUNNER_26 --body glaeda-mini --repo manaflow-ai/cmux
gh variable set MACOS_RUNNER_PR --body glaeda-mini --repo manaflow-ai/cmux
gh variable set MACOS_RUNNER_DUAL_XCODE --body glaeda-mini --repo manaflow-ai/cmux
```

cmux workflows read these as `runs-on: ${{ vars.MACOS_RUNNER_15 || 'blacksmith-6vcpu-macos-15' }}`.
Until cmux's `runs-on` expressions fall back to Blacksmith for fork pull
requests, routing `MACOS_RUNNER_PR` sends fork PR jobs here, where the job-started
hook refuses them: they fail instead of running on Blacksmith. Route
`MACOS_RUNNER_PR` only after that fallback lands. One mini runs one job at a time, so routing every variable to
it queues work behind it.

## 5. Rollback

Stop routing (jobs fall back to Blacksmith on their next run):

```bash
gh variable delete MACOS_RUNNER_15 --repo manaflow-ai/cmux
gh variable delete MACOS_RUNNER_26 --repo manaflow-ai/cmux
gh variable delete MACOS_RUNNER_PR --repo manaflow-ai/cmux
gh variable delete MACOS_RUNNER_DUAL_XCODE --repo manaflow-ai/cmux
```

Remove the runner:

```bash
scripts/glaeda-mini-setup --runner --uninstall            # plan
scripts/glaeda-mini-setup --runner --uninstall --apply    # deregister and remove
```

Uninstall acts on the directory, name and scope in the receipt; flags cannot redirect it. It unloads and removes the LaunchAgent
only if it still has the bytes this tool wrote, deregisters with a one-time removal
token (falling back to `DELETE .../actions/runners/<id>` when `gh` is present, and only for
the id this install registered), and removes
`~/actions-runner-glaeda` (including `_work`) only if the receipt created it and
the directory's marker still matches. If deregistration fails, the directory and
receipt stay so the command can be re-run. Nothing outside those paths is touched.

To stop a runner without removing it, use `cmux_mini_fix.sh runner_hold` (what
`glaeda-mini-fleet` drains with): it writes a mark under
`~/.local/state/glaeda/mini-fleet/runner-held/`, and `--apply` leaves a marked runner
stopped until `runner_release` starts it (uninstall drops the mark). A bare `launchctl disable` leaves no mark,
so the next `--apply` enables the label before its bootstrap and records `wasDisabled`
in the agent step of the receipt. To take a host out of the pools for good, drop its
`ci-runner` role and uninstall its runners.
