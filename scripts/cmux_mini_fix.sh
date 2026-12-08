#!/bin/bash
# Non-root repairs for one cmux build mini, one function per repair. glaeda-mini-fleet fix sends
# this file over SSH as the login user, after a WORKLOAD_PATH assignment and before one call such
# as `cmux_clone manaflow-ai/cmux main '~/cmux' 1`. Each function looks before it acts, so a rerun
# after a failure or an interruption resumes and a finished step says "unchanged". Nothing here
# uses sudo, and nothing removes or overwrites a file this file did not create, except cmux_rescue, which
# cleans the checkout only after its changes are on the remote.
set -euo pipefail
# share_recv reads a tar stream on stdin; everything else must not read from the SSH channel.
[ "${KEEP_STDIN:-}" = 1 ] || exec </dev/null
export PATH="$WORKLOAD_PATH:$HOME/.local/bin"
export GIT_TERMINAL_PROMPT=0 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_ASK=1
cd "$HOME"

say() { printf 'glaeda-mini-fleet: %s\n' "$*"; }
refuse() { say "refused: $*" >&2; exit 3; }
home() { printf '%s' "${1/#\~/$HOME}"; }

# >>> host gate (sudo-plan scripts inline this block too)
# The host is held while another build holds the fleet host lock (the flock with-host-lock, the build
# worker and the runner hook take) or an active glaeda-reservation/v1 marker names it; an unreadable or
# invalid marker counts as held (glaeda_reservation.py's rule). host_held prints why and succeeds when
# held; only perl's explicit "free" answer (exit 3) reads as free, so a perl failure holds the host.
# host_held reservation checks the reservation alone (a runner drain waits out the job holding the lock).
# perl, because a fresh mini has no Python and macOS has no flock(1).
GLAEDA_FLEET_DIR="${GLAEDA_FLEET_DIR:-/Users/Shared/cmux-build-fleet}"
host_held() {
  local out rc
  out=$(perl -MFcntl=:flock -MJSON::PP -MB -MPOSIX=strftime -e '
    my ($dir, $mode) = @ARGV;
    eval {
      sub flags { my $v = shift; return ref($v) ? 0 : B::svref_2object(\$v)->FLAGS }
      sub is_int { my $f = flags($_[0]); defined $_[0] && ($f & B::SVp_IOK) && !($f & (B::SVp_POK | B::SVp_NOK)) }
      sub is_str { my $f = flags($_[0]); defined $_[0] && ($f & B::SVp_POK) && !($f & (B::SVp_IOK | B::SVp_NOK)) }
      my $res = "$dir/reservation.json";
      if (-e $res) {
        open(my $fh, "<", $res) or do { print "reservation $res is unreadable\n"; exit 0 };
        my $text = do { local $/; <$fh> };
        my $doc = eval { JSON::PP->new->decode($text) };
        # JSON::PP reads 1e3 as an integer; Python (glaeda_reservation.py) does not, so require plain digits.
        my $plain = $text =~ /"since"\s*:\s*-?\d+\s*[,}]/ && $text =~ /"until"\s*:\s*-?\d+\s*[,}]/;
        my $why = ref($doc) ne "HASH" ? "not a JSON object"
          : (($doc->{schema} // "") ne "glaeda-reservation/v1") ? "schema is not glaeda-reservation/v1"
          : !(is_str($doc->{owner}) && is_str($doc->{purpose})) ? "owner or purpose is not a string"
          : !($plain && is_int($doc->{since}) && is_int($doc->{until})) ? "since or until is not integer Unix seconds" : "";
        if ($why ne "") { print "reservation $res is not a valid glaeda-reservation/v1 marker ($why)\n"; exit 0 }
        if (time() < $doc->{until}) {
          my $when = eval { strftime("%Y-%m-%dT%H:%M:%SZ", gmtime($doc->{until})) } // "Unix time $doc->{until}";
          printf "reserved by %s for %s until %s\n", $doc->{owner} || "?", $doc->{purpose} || "?", $when;
          exit 0;
        }
      }
      my $lock = "$dir/host.lock";
      if (($mode // "") ne "reservation" && -e $lock) {
        open(my $fh, "<", $lock) or do { print "cannot open the fleet host lock $lock\n"; exit 0 };
        # Exclusive: PR jobs on a mini with several runners hold it shared (glaeda-cmux-runner-hook).
        flock($fh, LOCK_EX | LOCK_NB) or do { print "held by another build (fleet host lock $lock)\n"; exit 0 };
        flock($fh, LOCK_UN);
      }
      print "free\n";
      exit 3;
    };
    print "cannot read the host lock and reservation: $@";
    exit 0;
  ' "$GLAEDA_FLEET_DIR" "${1:-all}" 2>&1) && rc=0 || rc=$?
  [ "$rc" = 3 ] && [ "$out" = free ] && return 1
  printf '%s\n' "${out:-cannot read the host lock and reservation (perl exit $rc)}"
  return 0
}
# <<< host gate

held_refuse() { say "held: $*, skipped" >&2; exit 20; }

host_check() {  # [reservation]: exit 0 when the host is free, 20 (and why on stdout) when it is held
  local why
  if why=$(host_held "${1:-all}"); then say "held: $why"; exit 20; fi
  say "free"
}

host_drain() {  # hold new jobs off the fleet host lock until stdin closes (glaeda-mini-fleet onboard --wait)
  # A host.lock.waiters entry <pid>-onboard, live while perl's pid is: the build worker then leases no new job or
  # step here, and what runs finishes, so the lock frees between jobs. It takes no lock itself. The caller closes
  # stdin (or its ssh drops) to remove the entry; no waiters dir means nothing to drain.
  # Bounded: an operator whose ssh vanished without the remote seeing EOF (Mac asleep, network gone) left the entry
  # live and the host's worker paused on host_lock_waiter for hours with no lock holder (2026-11-30). The caller
  # writes a byte every DRAIN_KEEPALIVE_S; once one has come, silence past DRAIN_SILENCE_S ends the drain, and no
  # drain outlives DRAIN_MAX_S (for callers that send no keepalive).
  [ -d "$GLAEDA_FLEET_DIR/host.lock.waiters" ] || { say "no host.lock.waiters here, nothing to drain"; return 0; }
  perl -e '
    my ($dir, $silence, $max) = @ARGV;
    my $waiter = "$dir/host.lock.waiters/$$-onboard";
    open(my $w, ">", $waiter) or do { print STDERR "glaeda-mini-fleet: cannot write $waiter ($!)\n"; exit 3 };
    close($w);
    $SIG{$_} = sub { unlink $waiter; exit 0 } for qw(TERM INT HUP);
    $| = 1; print "draining\n";
    my ($start, $heard, $buf) = (time, 0, "");
    while (1) {
      my $left = $start + $max - time;
      if ($left <= 0) { print STDERR "glaeda-mini-fleet: drain ended at its ${max}s bound\n"; last }
      my $wait = $heard ? $heard + $silence - time : $left;
      if ($wait <= 0) { print STDERR "glaeda-mini-fleet: drain ended, no keepalive for ${silence}s\n"; last }
      $wait = $left if $left < $wait;
      my $rin = ""; vec($rin, fileno(STDIN), 1) = 1;
      my $n = select(my $rout = $rin, undef, undef, $wait);
      next if $n <= 0;
      my $got = sysread(STDIN, $buf, 4096);
      last unless $got;
      $heard = time;
    }
    unlink $waiter;
  ' "$GLAEDA_FLEET_DIR" "${DRAIN_SILENCE_S:-120}" "${DRAIN_MAX_S:-18000}"
}

# One changing step at a time per host: an SSH timeout on the operator side does not stop the remote
# step, so a rerun must not start the same work beside it. A lock whose process is gone is taken over.
# No step starts while the host is held (see host_held). runner_hold honors only reservations: it exists to
# wait out the job that holds the fleet host lock. runner_release and runner_kick only restore runners,
# whose job hook guards the lock itself, so they skip the gate.
lock() {  # [reservation|none]: how much of the host gate this step honors (default: all)
  local dir="$HOME/.local/state/glaeda/mini-fleet/step.lock" pid why
  if [ "${1:-all}" != none ] && why=$(host_held "${1:-all}"); then held_refuse "$why"; fi
  mkdir -p "$(dirname "$dir")"
  if ! mkdir "$dir" 2>/dev/null; then
    pid=$(cat "$dir/pid" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then refuse "another glaeda-mini-fleet step (pid $pid) is still running here"; fi
  fi
  echo $$ > "$dir/pid"
  trap 'rm -f "$HOME/.local/state/glaeda/mini-fleet/step.lock/pid"; rmdir "$HOME/.local/state/glaeda/mini-fleet/step.lock" 2>/dev/null || true' EXIT
}

# The cmux checkout: a shallow clone of REF with submodules, as the fleet bootstrap reads them.
cmux_clone() {  # REPO REF ROOT DEPTH
  local root; root=$(home "$3")
  if [ -e "$root/.git" ]; then
    # An interrupted clone leaves a .git with no HEAD; building on it would fail later and obscurely.
    git -C "$root" rev-parse --verify -q HEAD >/dev/null || refuse "$root is an unfinished clone (no HEAD); move it aside"
    say "unchanged: $root is a checkout"; submodules "$3" "$4"; return
  fi
  [ ! -e "$root" ] || refuse "$root exists and is not a git checkout"
  git clone --depth 1 --branch "$2" --progress "https://github.com/$1.git" "$root"
  submodules "$3" "$4"
}

# Bring a clean checkout to REF. cmux_clone leaves an existing checkout where it is, and accept-local builds from
# it: 2026-11-29 a two-month-old shallow ~/cmux failed "No Xcode is pinned for macOS 27 runners". It never
# discards: a dirty tree, or commits no remote has, are refused. The fetch is shallow, so the branch is set to
# FETCH_HEAD (--ff-only fails on a shallow clone: "unrelated histories").
cmux_to_ref() {  # REPO REF ROOT DEPTH
  local root want; root=$(home "$3")
  [ -e "$root/.git" ] || refuse "$root is not a git checkout"
  if [ -n "$(git -C "$root" status --porcelain)" ]; then
    refuse "$root has local changes (git status --porcelain is not empty); commit, stash or move them, then run repair again. Nothing was changed"
  fi
  git -C "$root" fetch --depth 1 "https://github.com/$1.git" "$2"
  want=$(git -C "$root" rev-parse --verify -q 'FETCH_HEAD^{commit}') || refuse "fetching $2 from $1 gave no commit"
  if [ "$(git -C "$root" rev-parse HEAD)" = "$want" ]; then
    say "unchanged: $root is at $2 (${want:0:12})"; submodules "$3" "$4"; return
  fi
  if [ -n "$(git -C "$root" rev-list -n 1 HEAD --not --remotes --tags)" ]; then
    refuse "$root has commits that no remote has; push or move them, then run repair again. Nothing was changed"
  fi
  git -C "$root" checkout -q -B "$2" FETCH_HEAD
  say "moved: $root to $2 (${want:0:12})"
  submodules "$3" "$4"
}

# Local changes in the checkout are saved, never discarded, and the tree is then cleaned for the bootstrap.
# Untracked git checkouts inside it (a tool run with the checkout as its working directory leaves these; a
# commit would only keep their gitlinks) move aside to ~/.local/state/glaeda/mini-fleet/rescued/STAMP. Everything
# else is committed, from a scratch index so HEAD and the tree stay as they are, and pushed to origin as a new
# branch rescue/HOST-STAMP (never forced; a name already taken is refused). Only once ls-remote shows that branch
# at that commit is the tree reset to HEAD and its untracked files cleaned (ignored files, such as the GhosttyKit
# build, stay). A refused or failed push changes nothing. Names that look like secrets are never pushed.
cmux_rescue() {  # ROOT HOST
  local root stamp branch dirty nested rel aside tree commit seen idx
  root=$(home "$1")
  [ -e "$root/.git" ] || refuse "$root is not a git checkout"
  if [ -z "$(git -C "$root" status --porcelain)" ]; then say "unchanged: $root has no local changes"; return; fi
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  aside="$HOME/.local/state/glaeda/mini-fleet/rescued/$stamp"
  while IFS= read -r rel; do
    case "$rel" in */) ;; *) continue ;; esac
    [ -e "$root/$rel.git" ] || continue
    mkdir -p "$aside/$(dirname "$rel")"
    mv "$root/${rel%/}" "$aside/${rel%/}"
    say "moved aside: $rel (a git checkout of its own) to $aside/${rel%/}"
  done < <(git -C "$root" ls-files -o --exclude-standard)
  dirty=$(git -C "$root" status --porcelain)
  if [ -z "$dirty" ]; then say "rescued: $root is clean"; return; fi
  if nested=$(git -C "$root" ls-files -m -o --exclude-standard | grep -E '(^|/)(\.env[^/]*|id_[a-z0-9]+|[^/]*\.(pem|key|p12)|credentials[^/]*)$'); then
    refuse "$root has changes named like secrets ($(printf '%s' "$nested" | head -3 | tr '\n' ' ')); move them, then run repair again. Nothing was changed"
  fi
  branch="rescue/$2-$stamp"
  if [ -n "$(git -C "$root" ls-remote origin "refs/heads/$branch")" ]; then refuse "origin already has $branch. Nothing was changed"; fi
  idx=$(mktemp)
  trap 'rm -f "$idx"' RETURN
  GIT_INDEX_FILE="$idx" git -C "$root" read-tree HEAD
  GIT_INDEX_FILE="$idx" git -C "$root" add -A
  tree=$(GIT_INDEX_FILE="$idx" git -C "$root" write-tree)
  commit=$(GIT_AUTHOR_NAME=rescue GIT_AUTHOR_EMAIL=rescue@localhost \
    GIT_COMMITTER_NAME=rescue GIT_COMMITTER_EMAIL=rescue@localhost \
    git -C "$root" commit-tree "$tree" -p HEAD -m "rescue: local changes in $1 on $2 at $stamp")
  git -C "$root" update-ref "refs/rescue/$stamp" "$commit"
  git -C "$root" push origin "$commit:refs/heads/$branch" || refuse "pushing $branch to origin failed; the commit is kept as refs/rescue/$stamp. Nothing was changed"
  seen=$(git -C "$root" ls-remote origin "refs/heads/$branch" | cut -f1)
  [ "$seen" = "$commit" ] || refuse "origin shows $branch at '${seen:-nothing}', not ${commit:0:12}. Nothing was changed"
  git -C "$root" reset -q --hard HEAD
  git -C "$root" clean -q -fd
  say "rescued: $root changes are on origin as $branch (${commit:0:12}); the tree is clean"
}

submodules() {  # ROOT DEPTH (0 means full history)
  local root; root=$(home "$1")
  [ -e "$root/.git" ] || refuse "$root is not a git checkout"
  if [ "$2" = 0 ]; then
    git -C "$root" submodule update --init --recursive --progress
  else
    git -C "$root" submodule update --init --recursive --depth "$2" --progress
  fi
  say "submodules: $(git -C "$root" submodule status --recursive | grep -c '^ ' || true) initialized"
}

# A relocatable CPython that the operator copied to DIR becomes ~/.local/bin/python3.
python_prepare() {  # DIR
  mkdir -p "$HOME/.local/bin" "$(home "$1")"
}

python_link() {  # DIR MIN
  local dir link="$HOME/.local/bin/python3"; dir=$(home "$1")
  "$dir/bin/python3" -c 'import sys; want = tuple(int(p) for p in sys.argv[1].split(".")); sys.exit(sys.version_info[:len(want)] < want)' "$2" \
    || refuse "$dir/bin/python3 does not run or is older than $2"
  if [ -e "$link" ] || [ -L "$link" ]; then
    case "$(readlink "$link" || true)" in
      "$HOME"/.local/python-*) ;;
      *) refuse "$link exists and was not made by glaeda-mini-fleet; move it aside first" ;;
    esac
  fi
  ln -sfn "$dir/bin/python3" "$link"
  say "python3: $("$link" --version)"
}

rust_default() {  # TOOLCHAIN
  rustup default "$1"
}

rust_channel() {  # ROOT CHANNEL (the toolchain rust-toolchain.toml in the checkout names)
  cd "$(home "$1")" && rustup toolchain install "$2" --profile minimal
}

# Glaeda itself: the checkout glaeda-mini-enroll runs from, then its user-level setup.
glaeda() {  # PYTHON [--headless]
  local dir="$HOME/glaeda"
  if [ ! -f "$dir/scripts/cmux_fleet.py" ]; then
    [ ! -e "$dir" ] || refuse "$dir exists and is not a Glaeda checkout"
    # the fleet's read-only mirror of teamleaderleo/glaeda (docs/GLAEDA_OTA.md, Fleet mirror)
    git clone --depth 1 --progress https://github.com/manaflow-ai/glaeda.git "$dir"
  fi
  # an older checkout's setup predates --ota-source; glaeda-mirror.sh in hq sets it on such hosts later
  local ota=()
  grep -q -- '--ota-source' "$dir/scripts/glaeda-mini-setup" && ota=(--ota-source manaflow-ai/glaeda)
  local headless=()
  [ "${2:-}" = "--headless" ] && headless=(--headless)
  "$(home "$1")" "$dir/scripts/glaeda-mini-setup" --apply ${headless[@]+"${headless[@]}"} ${ota[@]+"${ota[@]}"}
}

# ~/glaeda at one commit for the whole run (glaeda-mini-fleet passes --glaeda-ref, else the tip of main), so
# every host runs the same glaeda-mini-enroll and staging verifier; that commit must know every FLAG onboarding
# passes (default --renew). A clean fetch of exactly that commit and a detached checkout; local changes refuse.
glaeda_sync() {  # COMMIT [FLAG...]
  local dir="$HOME/glaeda" head enroll flag commit="$1"; shift
  [ $# -gt 0 ] || set -- --renew
  set -- "$commit" "$@"
  [ -f "$dir/scripts/cmux_fleet.py" ] || refuse "$dir is not a Glaeda checkout; run glaeda-mini-fleet fix first"
  head=$(git -C "$dir" rev-parse -q --verify HEAD || true)
  if [ "$head" != "$1" ]; then
    [ -z "$(git -C "$dir" status --porcelain=v1 --untracked-files=no)" ] || refuse "$dir has local changes; commit or move them aside"
  fi
  if ! git -C "$dir" cat-file -e "$1^{commit}" 2>/dev/null; then
    if [ "$(git -C "$dir" rev-parse --is-shallow-repository)" = true ]; then
      git -C "$dir" fetch --quiet --depth 1 origin "$1"
    else
      git -C "$dir" fetch --quiet origin "$1"
    fi
  fi
  # Captured, not piped into grep -q: under pipefail an early grep exit would fail git show.
  enroll=$(git -C "$dir" show "$1:scripts/glaeda-mini-enroll")
  for flag in "${@:2}"; do
    case "$enroll" in
      *"\"$flag\""*) ;;
      *) refuse "glaeda ${1:0:12} predates glaeda-mini-enroll $flag" ;;
    esac
  done
  # Checked after the options, so a head that lacks one is refused rather than reported unchanged.
  if [ "$head" = "$1" ]; then say "unchanged: ~/glaeda is at ${1:0:12}"; return; fi
  git -C "$dir" checkout --quiet --detach "$1"
  say "~/glaeda moved from ${head:0:12} to ${1:0:12}"
}

# Homebrew in an /opt/homebrew the login user owns (sudo-plan creates it), without the brew.sh installer, which
# stalls on a Command Line Tools install the selected Xcode makes moot. A shallow fetch of Homebrew/brew from a
# LAN peer's /opt/homebrew when given (ssh://user@peer/opt/homebrew), else from UPSTREAM; origin is always
# UPSTREAM afterwards, so brew update reads GitHub. Only an empty prefix (directories alone, as a stalled
# installer leaves it) is filled; an unfinished fetch (a .git, no brew) resumes.
homebrew_fetch() {  # UPSTREAM [PEER_URL [IDENTITY]]
  local dir="${GLAEDA_HOMEBREW_DIR:-/opt/homebrew}" upstream="$1" peer="${2:-}" identity="${3:-}" tag ref
  if [ -x "$dir/bin/brew" ]; then say "unchanged: $dir has brew"; return; fi
  [ -d "$dir" ] || refuse "$dir does not exist; glaeda-mini-fleet sudo-plan creates it"
  [ -O "$dir" ] || refuse "$dir is not $(id -un)'s; glaeda-mini-fleet sudo-plan hands it over"
  if [ ! -d "$dir/.git" ]; then
    [ -z "$(find "$dir" -mindepth 1 -not -type d 2>/dev/null | head -1)" ] || \
      refuse "$dir has files but no brew; move them aside"
    git -C "$dir" init -q
  fi
  export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new${identity:+ -i $identity}"
  if [ -n "$peer" ] && git -C "$dir" fetch --quiet --depth 1 "$peer" HEAD; then
    say "fetched Homebrew/brew from $peer"
  else
    [ -z "$peer" ] || say "could not fetch from $peer; fetching $upstream"
    # The newest release tag, as the brew.sh installer checks out; HEAD only when there is none.
    tag=$(git ls-remote --tags --refs "$upstream" | sed -n 's#.*refs/tags/\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$#\1#p' \
      | sort -t. -k1,1n -k2,2n -k3,3n | tail -1 || true)
    ref=HEAD; [ -z "$tag" ] || ref="+refs/tags/$tag:refs/tags/$tag"
    git -C "$dir" fetch --quiet --depth 1 "$upstream" "$ref"
  fi
  git -C "$dir" checkout --quiet --detach FETCH_HEAD
  if git -C "$dir" remote get-url origin >/dev/null 2>&1; then
    git -C "$dir" remote set-url origin "$upstream"
  else
    git -C "$dir" remote add origin "$upstream"
  fi
  [ -x "$dir/bin/brew" ] || refuse "$dir/bin/brew is missing after the checkout"
  say "Homebrew $(git -C "$dir" describe --tags --always 2>/dev/null) in $dir"
}

# ---- The GitHub Actions runner's launchd agent, which glaeda-cmux-runner --apply installs in the
# login user's GUI domain. runner_hold stops it once its current job ends and marks it held; runner_release
# starts what runner_hold stopped (if-eligible: only while the enrollment is eligible, as after a renewal
# that failed before it quarantined); runner_kick restarts a loaded agent whose listener is gone. The held
# marks are what repair reads.
held_dir() { printf '%s' "$HOME/.local/state/glaeda/mini-fleet/runner-held"; }

runner_plist() {  # DIR: the runner's LaunchAgent or headless LaunchDaemon, or fail
  local plist; plist=$(cat "$1/.service" 2>/dev/null || true)
  local base; base=$(basename "$1")
  if [ -z "$plist" ] && [ "$base" = actions-runner-glaeda ]; then
    plist="$HOME/Library/LaunchAgents/com.teamleaderleo.glaeda.cmux-runner.plist"
  elif [ -z "$plist" ] && [[ "$base" =~ ^actions-runner-glaeda-([0-9]+)$ ]]; then  # --instance K
    plist="$HOME/Library/LaunchAgents/com.teamleaderleo.glaeda.cmux-runner.${BASH_REMATCH[1]}.plist"
  fi
  if { [ -z "$plist" ] || [ ! -f "$plist" ]; } && [ "$base" = actions-runner-glaeda ]; then
    plist="/Library/LaunchDaemons/com.teamleaderleo.glaeda.cmux-runner.plist"
  elif { [ -z "$plist" ] || [ ! -f "$plist" ]; } && [[ "$base" =~ ^actions-runner-glaeda-([0-9]+)$ ]]; then
    plist="/Library/LaunchDaemons/com.teamleaderleo.glaeda.cmux-runner.${BASH_REMATCH[1]}.plist"
  fi
  [ -n "$plist" ] && [ -f "$plist" ] || return 1
  printf '%s' "$plist"
}

runner_domain() {
  case "$1" in
    /Library/LaunchDaemons/*) printf 'system' ;;
    *) printf 'gui/%s' "$(id -u)" ;;
  esac
}

runner_launchctl() {
  local plist="$1"
  shift
  case "$plist" in
    /Library/LaunchDaemons/*) sudo -n launchctl "$@" ;;
    *) launchctl "$@" ;;
  esac
}

runner_idle() {  # DIR: true only when that runner has no job, as the gate and glaeda-cmux-runner decide it (a
  # Worker under bin or a self-update's bin.<version>, or a request its live listener took). The runner's own hook
  # answers, else the fleet copy's; with neither, or any other answer (a crash, an older hook), it has a job.
  local hook="$1/glaeda-hooks/glaeda-cmux-runner-hook" py="$HOME/.local/bin/python3" rc=0
  [ -x "$py" ] || py=python3
  [ -f "$hook" ] || hook="$HOME/glaeda-runner/scripts/glaeda-cmux-runner-hook"
  [ -f "$hook" ] || return 1
  "$py" "$hook" busy --runner-dir "$1" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 3 ]
}

runner_re() {  # DIR as a literal pgrep pattern
  printf '%s' "$1" | sed 's/[][\.*^$+?(){}|]/\\&/g'
}

runner_supervisors() {  # DIR: the pgrep pattern for its listeners and what starts them (the gate, run.sh, run-helper.sh)
  local re; re=$(runner_re "$1")
  printf '%s' "$re/bin[^/ ]*/Runner\.Listener|listen --runner-dir $re( |\$)|$re/run(-helper)?\.sh"
}

runner_freeze() {  # DIR: SIGSTOP its listeners and their spawners until a look finds none left running; false when
  # a signal failed or the tree kept changing (pkill 1, nothing matched, is fine)
  local rc tries=0 pattern table matches running; pattern=$(runner_supervisors "$1")
  while [ "$tries" -lt 5 ]; do
    tries=$((tries + 1))
    rc=0; pkill -STOP -f "$pattern" 2>/dev/null || rc=$?
    [ "$rc" -le 1 ] || return 1
    # every match stopped (state T): nothing of it can start a listener or take a job now. A ps that fails is no proof.
    table=$(ps -axww -o stat=,command=) || return 1
    rc=0; matches=$(printf '%s\n' "$table" | grep -E -- "$pattern") || rc=$?
    [ "$rc" -le 1 ] || return 1  # grep's 1 is no match; anything else is a failed look
    running=$(printf '%s\n' "$matches" | awk 'NF && $1 !~ /^T/') || return 1
    [ -n "$running" ] || return 0
  done
  return 1
}

runner_thaw() {  # DIR
  pkill -CONT -f "$(runner_supervisors "$1")" 2>/dev/null || true
}

runner_hold() {  # WAIT_SECONDS
  local r dir plist label domain deadline disabled stop_deadline
  mkdir -p "$(held_dir)"
  for r in "$HOME"/actions-runner*/.runner; do
    [ -f "$r" ] || continue
    dir=$(dirname "$r")
    plist=$(runner_plist "$dir") || { say "$dir has no launchd agent; nothing to stop"; continue; }
    label=$(basename "$plist" .plist)
    domain=$(runner_domain "$plist")
    if ! runner_launchctl "$plist" print "$domain/$label" >/dev/null 2>&1; then say "unchanged: $label is not loaded"; continue; fi
    deadline=$(( $(date +%s) + $1 ))
    # the last look and the stop happen with its listener frozen, as the gate's own stop: it cannot take a job between
    while ! { runner_freeze "$dir" && runner_idle "$dir"; }; do
      runner_thaw "$dir"
      [ "$(date +%s)" -lt "$deadline" ] || refuse "$label is still running a job after $1 seconds; rerun once it ends"
      say "$label is running a job; waiting for it to end"
      sleep 30
    done
    : > "$(held_dir)/$(basename "$dir")"
    disabled=1
    runner_launchctl "$plist" disable "$domain/$label" || disabled=
    [ -z "$disabled" ] || runner_launchctl "$plist" bootout "$domain/$label" 2>/dev/null || true
    runner_thaw "$dir"  # gone after the bootout, else thawed
    if [ -z "$disabled" ]; then
      case "$plist" in
        /Library/LaunchDaemons/*) say "marked $label held; launchd disable was refused, the listener gate remains active"; continue ;;
        *) refuse "could not disable $label" ;;
      esac
    fi
    case "$plist" in
      /Library/LaunchDaemons/*) say "held $label; the headless listener gate remains active"; continue ;;
    esac
    # bootout returns before launchd has removed a job that is still exiting: give it a bounded 30 s to go.
    # 2026-11-29 cmux12s: the print right after found cmux-runner.1 still loaded, repair refused "could not stop",
    # and a minute later the job was gone.
    stop_deadline=$(( $(date +%s) + 30 ))
    while runner_launchctl "$plist" print "$domain/$label" >/dev/null 2>&1; do
      [ "$(date +%s)" -lt "$stop_deadline" ] || refuse "could not stop $label"
      sleep 1
    done
    say "stopped $label; it starts again once the node is eligible"
  done
}

runner_release() {  # [if-eligible]
  local r dir plist label domain state
  if [ "${1:-}" = if-eligible ]; then
    state=$(plutil -extract state raw "${XDG_CONFIG_HOME:-$HOME/.config}/glaeda/cmux-fleet/enrollment.json" 2>/dev/null || true)
    if [ "$state" != eligible ]; then say "runners stay held: the node is ${state:-not enrolled}"; return; fi
  fi
  for r in "$HOME"/actions-runner*/.runner; do
    [ -f "$r" ] || continue
    dir=$(dirname "$r")
    [ -f "$(held_dir)/$(basename "$dir")" ] || continue
    plist=$(runner_plist "$dir") || { say "$dir has no launchd agent; glaeda-cmux-runner --apply installs it"; continue; }
    label=$(basename "$plist" .plist)
    domain=$(runner_domain "$plist")
    if ! runner_launchctl "$plist" enable "$domain/$label"; then
      case "$plist" in
        /Library/LaunchDaemons/*)
          if pgrep -f "$dir/bin/Runner.Listener" >/dev/null 2>&1; then
            rm -f "$(held_dir)/$(basename "$dir")"
            say "released $label; its headless listener was already running"
            continue
          fi
          ;;
      esac
      refuse "could not enable $label"
    fi
    runner_launchctl "$plist" print "$domain/$label" >/dev/null 2>&1 || runner_launchctl "$plist" bootstrap "$domain" "$plist" \
      || refuse "could not start $label; the runner runs in the GUI session, so log in on the mini (or enable auto-login)"
    rm -f "$(held_dir)/$(basename "$dir")"
    say "started $label"
  done
}

runner_kick() {
  local r dir plist label domain
  for r in "$HOME"/actions-runner*/.runner; do
    [ -f "$r" ] || continue
    dir=$(dirname "$r")
    plist=$(runner_plist "$dir") || continue
    label=$(basename "$plist" .plist)
    domain=$(runner_domain "$plist")
    runner_launchctl "$plist" print "$domain/$label" >/dev/null 2>&1 || continue
    if ! pgrep -f "$dir/bin/Runner.Listener" >/dev/null 2>&1; then
      runner_launchctl "$plist" kickstart -k "$domain/$label"
      say "restarted $label"
    fi
  done
}

# Xcode 26 ships Metal separately; the fleet bootstrap runs xcrun metal.
metal() {  # DEVELOPER_DIR
  if DEVELOPER_DIR="$1" xcrun metal --version >/dev/null 2>&1; then say "unchanged: Metal toolchain present"; return; fi
  DEVELOPER_DIR="$1" xcodebuild -downloadComponent MetalToolchain
  DEVELOPER_DIR="$1" xcrun metal --version | head -1
}

ios_runtime_ready() {  # DEVELOPER_DIR BUILD: the runtime is listed and available (the probe's own reading)
  DEVELOPER_DIR="$1" xcrun simctl list runtimes </dev/null 2>/dev/null |
    grep -E "^iOS [0-9.]+ \([0-9.]+ - $2\) - com\.apple\.[A-Za-z0-9.-]+ *\$" >/dev/null  # no -q: pipefail
}
data_free_kib() {
  df -k /System/Volumes/Data 2>/dev/null | awk 'NR == 2 { print $4; found = 1 } END { exit !found }' ||
    df -k / | awk 'NR == 2 { print $4 }'
}
ios_runtime_install() {  # DEVELOPER_DIR BUILD NEED_GIB FLOOR_GIB: the download itself, with the host already drained
  local before after
  # A booted simulator runs launchd_sim; adding a runtime under it can restart CoreSimulatorService.
  if pgrep -x launchd_sim >/dev/null 2>&1; then held_refuse "a simulator is running"; fi
  before=$(data_free_kib)
  if [ "$before" -lt $((($3 + $4) * 1048576)) ]; then
    refuse "$((before / 1048576)) GiB free on the Data volume; the download needs $(($3 + $4)) ($3 above the $4 GiB floor)"
  fi
  DEVELOPER_DIR="$1" xcodebuild -downloadPlatform iOS
  after=$(data_free_kib)
  ios_runtime_ready "$1" "$2" ||
    refuse "the download finished but runtime $2 is not available; this Xcode yields: $(DEVELOPER_DIR="$1" xcrun simctl list runtimes </dev/null 2>/dev/null | grep '^iOS' | tr '\n' ';')"
  say "iOS simulator runtime $2 available; used $(((before - after) * 1024)) bytes, $((after / 1048576)) GiB free"
}
ios_runtime() {  # DEVELOPER_DIR BUILD NEED_GIB FLOOR_GIB WAIT_SECONDS [GRACE_SECONDS]: add the pinned Xcode's iOS runtime,
  # never remove one
  if ios_runtime_ready "$1" "$2"; then say "unchanged: iOS simulator runtime $2 available"; return; fi
  if pgrep -x launchd_sim >/dev/null 2>&1; then held_refuse "a simulator is running"; fi
  # No fleet dir: nothing here takes the fleet host lock (the build worker, its run-worker.sh and the runner hook's
  # ledger all live in that dir), so there is nothing to drain.
  [ -d "$GLAEDA_FLEET_DIR" ] || { ios_runtime_install "$1" "$2" "$3" "$4"; return; }
  # The fleet host lock, held exclusively for the whole download, so no build or ci-step runs beside it (each holds it,
  # steps shared); perl creates it (0660, as the worker does) when it is absent. First a host.lock.waiters entry
  # <pid>-ios-runtime, live while perl's pid is: the build worker then leases no new job or step here, and what runs
  # finishes. perl waits up to WAIT_SECONDS for the lock, then runs the download as a child in its own process group
  # (the lock fd is close-on-exec, so nothing the download starts keeps it). A TERM, INT or HUP to perl (an ssh drop,
  # the step's timeout) goes on to that group, and perl keeps the lock and the entry until no process of the group is
  # left (KILL 60 s after the signal), so no build starts beside a download that outlives its caller.
  perl -MFcntl=:flock,O_RDONLY,O_CREAT,O_NOFOLLOW -MPOSIX=:signal_h,:sys_wait_h,setpgid -e '
    my ($lock, $wait, $grace) = splice(@ARGV, 0, 3);
    my $waiter = "";
    sub leave { unlink $waiter if $waiter ne ""; print STDERR "glaeda-mini-fleet: $_[1]\n" if $_[1]; exit $_[0] }
    my $fh;
    sysopen($fh, $lock, O_RDONLY | O_CREAT | O_NOFOLLOW, 0660) or leave(20, "held: cannot open $lock ($!), skipped");
    if (-d "$lock.waiters") {
      my $w; $waiter = "$lock.waiters/$$-ios-runtime";
      if (open($w, ">", $waiter)) { close($w) } else { $waiter = "" }
    }
    my ($deadline, $said) = (time() + $wait, 0);
    until (flock($fh, LOCK_EX | LOCK_NB)) {
      leave(20, "held: $lock still held after ${wait}s, skipped") if time() >= $deadline;
      print "glaeda-mini-fleet: waiting for the jobs holding $lock to finish (no new ones start)\n" unless $said++;
      sleep 2;
    }
    # TERM, INT and HUP are blocked from before the fork until the child has its own group and the handler is
    # set, so none can end perl (and drop the lock) in between; one that came meanwhile is delivered after.
    my $sigs = POSIX::SigSet->new(SIGTERM, SIGINT, SIGHUP);
    sigprocmask(SIG_BLOCK, $sigs) or leave(3, "refused: sigprocmask: $!");
    my $pid = fork();
    defined $pid or leave(3, "refused: fork: $!");
    if (!$pid) {
      setpgid(0, 0);
      $SIG{$_} = "DEFAULT" for qw(TERM INT HUP PIPE);
      sigprocmask(SIG_UNBLOCK, $sigs);
      exec { $ARGV[0] } @ARGV;
      POSIX::_exit(127);
    }
    setpgid($pid, $pid);  # also here, so the group exists before any signal is passed on
    my ($rc, $stop_at, $killed) = (undef, 0, 0);
    $SIG{$_} = sub { $stop_at ||= time() + $grace; kill "TERM", -$pid } for qw(TERM INT HUP);
    $SIG{PIPE} = "IGNORE";
    sigprocmask(SIG_UNBLOCK, $sigs);
    # Wait for the child, then for every process left in its group. GRACE_SECONDS (60) after a signal, or after the
    # child ended, the group gets KILL; the lock and the waiter entry stay until no process of it is left.
    while (1) {
      if (!defined $rc) {
        my $r = waitpid($pid, WNOHANG);
        if ($r == $pid) { $rc = $?; $stop_at ||= time() + $grace }
      }
      last if defined $rc && !kill(0, -$pid);
      if ($stop_at && time() >= $stop_at && !$killed) { kill "KILL", -$pid; $killed = 1 }
      select(undef, undef, undef, 0.2);
    }
    leave($rc & 127 ? 128 + ($rc & 127) : $rc >> 8);
  ' "$GLAEDA_FLEET_DIR/host.lock" "$5" "${6:-60}" /bin/bash -c "$(declare -f say refuse held_refuse data_free_kib ios_runtime_ready ios_runtime_install)
set -euo pipefail; ios_runtime_install \"\$@\"" ios_runtime "$1" "$2" "$3" "$4"
}
# cmux scripts/setup.sh builds GhosttyKit, the artifacts the bootstrap checks for.
cmux_setup() {  # ROOT DEVELOPER_DIR
  cd "$(home "$1")" && DEVELOPER_DIR="$2" ./scripts/setup.sh
}

# The reviewed Glaeda candidate, where glaeda-mini-enroll --candidate is pointed at it.
candidate_dir() {  # SOURCE12
  mkdir -p "$HOME/Library/Caches/cmux-fleet/glaeda-candidate-$1"
}

candidate_check() {  # SOURCE12 NAME SHA256: exit 0 when the archive is in place, 10 when it is absent
  local file="$HOME/Library/Caches/cmux-fleet/glaeda-candidate-$1/$2"
  [ -f "$file" ] || exit 10
  local got; got=$(shasum -a 256 "$file" | cut -d' ' -f1)
  [ "$got" = "$3" ] || refuse "$file has sha256 $got, want $3; move it aside"
  say "unchanged: $file matches"
}

candidate_place() {  # SOURCE12 NAME SHA256: verify the copy, then move it into place
  local dir="$HOME/Library/Caches/cmux-fleet/glaeda-candidate-$1"
  local got; got=$(shasum -a 256 "$dir/$2.partial" | cut -d' ' -f1)
  [ "$got" = "$3" ] || refuse "$dir/$2.partial has sha256 $got, want $3"
  mv -n "$dir/$2.partial" "$dir/$2"
  [ ! -e "$dir/$2.partial" ] || refuse "$dir/$2 appeared during the copy; $2.partial was left for inspection"
  say "staged: $dir/$2"
}

# ---- LAN seeding (glaeda-mini-fleet share). On the source, share_prepare readies THING once (only
# metal needs it: an exported bundle), share_source checks it and share_send writes it as a tar
# stream to stdout without the step lock, so one source can feed several peers at once. On the peer,
# share_have says whether it is already there, share_recv unpacks the stream into a staging
# directory, and share_finish moves it into place and verifies it. THING is xcode, metal, brew,
# rustup, candidate or python; the arguments follow it.

share_stage() {  # THING ARGS...: the staging directory on the peer, on the same volume as the target
  case "$1" in
    xcode) printf '%s/.glaeda-share.partial' "$(dirname "$2")" ;;
    candidate) printf '%s/Library/Caches/cmux-fleet/glaeda-candidate-%s/.glaeda-share.partial' "$HOME" "$2" ;;
    rustup) printf '%s/.rustup/.glaeda-share.partial' "$HOME" ;;
    python) printf '%s/.local/.glaeda-share.partial' "$HOME" ;;
    metal) printf '%s/Library/Caches/glaeda/share/metal' "$HOME" ;;
    brew) printf '%s/Library/Caches/glaeda/share/homebrew/downloads' "$HOME" ;;
    *) refuse "unknown thing $1" ;;
  esac
}

xcode_matches() {  # APP VERSION BUILD
  [ -d "$1" ] && [ ! -L "$1" ] || return 1
  local v b
  v=$(plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist" 2>/dev/null) || return 1
  b=$(plutil -extract ProductBuildVersion raw "$1/Contents/version.plist" 2>/dev/null) || return 1
  [ "$v|$b" = "$2|$3" ]
}

python_ours() {  # print the ~/.local/python-* directory ~/.local/bin/python3 points into, or fail
  local target; target=$(readlink "$HOME/.local/bin/python3" 2>/dev/null) || return 1
  case "$target" in "$HOME"/.local/python-*/bin/python3) dirname "$(dirname "$target")" ;; *) return 1 ;; esac
}

python_at_least() {  # PYTHON MIN
  "$1" -c 'import sys; want = tuple(int(p) for p in sys.argv[1].split(".")); sys.exit(sys.version_info[:len(want)] < want)' "$2"
}

brew_downloads() {  # the Homebrew owner's download cache, or fail
  [ -d /opt/homebrew/Cellar ] || return 1
  local owner; owner=$(stat -f %Su /opt/homebrew/Cellar)
  if [ "$owner" = "$(id -un)" ]; then printf '%s/downloads' "$(brew --cache)"; else printf '/Users/%s/Library/Caches/Homebrew/downloads' "$owner"; fi
}

share_source() {  # THING ARGS...: exit 0 when this host can seed THING
  case "$1" in
    xcode) xcode_matches "$2" "$3" "$4" || refuse "$2 is not Xcode $3 ($4) here" ;;
    candidate) candidate_check "$2" "$3" "$4" >/dev/null ;;
    python) local dir; dir=$(python_ours) || refuse "~/.local/bin/python3 here is not a relocatable CPython under ~/.local"
            python_at_least "$dir/bin/python3" "$2" || refuse "$dir is older than $2" ;;
    rustup) [ -n "$(ls "$HOME/.rustup/toolchains" 2>/dev/null)" ] || refuse "no rustup toolchains here" ;;
    brew) local d; d=$(brew_downloads) || refuse "no Homebrew here"
          [ -r "$d" ] && [ -x "$d" ] || refuse "$d is not readable by $(id -un)" ;;
    metal) local b; b=$(ls -d "$(share_stage metal)"/*.exportedBundle 2>/dev/null | tail -1 || true)
           [ -n "$b" ] || refuse "no exported Metal toolchain bundle here yet (share prepares one: about 700 MB)"
           say "metal: $b" ;;
    *) refuse "unknown thing $1" ;;
  esac
}

share_prepare() {  # THING ARGS...: ready THING on the source; for metal, export a bundle once
  if [ "$1" != metal ]; then share_source "$@"; return; fi
  local stage tmp; stage=$(share_stage metal)
  mkdir -p "$stage"
  if ! ls -d "$stage"/*.exportedBundle >/dev/null 2>&1; then
    # Export beside the cache and move it in whole, so an interrupted export is never shipped.
    tmp=$(mktemp -d "$stage.export.XXXXXX")
    DEVELOPER_DIR="$2" xcodebuild -downloadComponent MetalToolchain -exportPath "$tmp"
    mv "$tmp"/*.exportedBundle "$stage"/
    rmdir "$tmp"
  fi
  share_source "$@"
}

share_have() {  # THING ARGS...: exit 0 when this host already has THING, 1 (10 for candidate) when it needs it
  case "$1" in
    xcode) if [ -e "$2" ] || [ -L "$2" ]; then xcode_matches "$2" "$3" "$4" || refuse "$2 exists and is not Xcode $3 ($4)"; say "unchanged: $2"; exit 0; fi; exit 1 ;;
    candidate) candidate_check "$2" "$3" "$4" ;;  # exits 10 when absent
    python) local p="$HOME/.local/bin/python3"; [ -x "$p" ] && python_at_least "$p" "$2" && { say "unchanged: $p"; exit 0; }; exit 1 ;;
    metal) DEVELOPER_DIR="$2" xcrun metal --version >/dev/null 2>&1 && { say "unchanged: Metal toolchain present"; exit 0; }; exit 1 ;;
    rustup|brew) exit 1 ;;
    *) refuse "unknown thing $1" ;;
  esac
}

share_send() {  # THING ARGS...: a tar stream of THING on stdout; progress on stderr
  share_source "$@" >&2
  case "$1" in
    xcode) tar -C "$(dirname "$2")" -cf - "$(basename "$2")" ;;
    candidate) tar -C "$HOME/Library/Caches/cmux-fleet/glaeda-candidate-$2" -cf - "$3" ;;
    python) local dir; dir=$(python_ours); tar -C "$HOME/.local" -cf - "$(basename "$dir")" ;;
    rustup) tar -C "$HOME/.rustup" -cf - toolchains $(cd "$HOME/.rustup" && ls -d update-hashes 2>/dev/null) ;;
    brew) local d; d=$(brew_downloads); (cd "$d" && { ls | grep -E 'bottle' | grep -v '\.incomplete$' || true; } | tar -cf - -T -) ;;
    metal) local stage; stage=$(share_stage metal)
           tar -C "$stage" -cf - "$(basename "$(ls -d "$stage"/*.exportedBundle | tail -1)")" ;;
  esac
}

share_recv() {  # THING ARGS...: unpack the stream on stdin into the staging directory
  local stage; stage=$(share_stage "$@")
  # A staging directory named *.glaeda-share.partial is only ever this file's; start it fresh.
  case "$stage" in */.glaeda-share.partial) rm -rf "$stage" ;; esac
  mkdir -p "$stage"
  # Progress bound: a copy gaining under SHARE_MIN_MB_PER_MIN over SHARE_WINDOW_S is stopped (exit 75), so the
  # caller fails over instead of waiting out its multi-hour timeout. 2026-11-27 an Xcode copy crawled at about
  # 0.4 MB/s for 70 min with nothing noticing. A copy that finishes inside its first window is never judged.
  local window=${SHARE_WINDOW_S:-600} min_mb=${SHARE_MIN_MB_PER_MIN:-100} pid last now size
  tar -C "$stage" -xf - <&0 &
  pid=$!
  last=$(du -sk "$stage" 2>/dev/null | cut -f1); now=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1; now=$((now + 1))
    [ "$now" -ge "$window" ] || continue
    size=$(du -sk "$stage" 2>/dev/null | cut -f1)
    if [ $(( (${size:-0} - ${last:-0}) * 60 / window )) -lt $((min_mb * 1024)) ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
      say "share too slow: $(( (${size:-0} - ${last:-0}) / 1024 )) MB in ${window}s, under ${min_mb} MB/min; stopped (staged part kept)"
      return 75
    fi
    last=$size; now=0
  done
  wait "$pid"
}

share_finish() {  # THING ARGS...: move what share_recv staged into place, never over something already there
  local stage entry; stage=$(share_stage "$@")
  case "$1" in
    xcode)
      # mv into an existing directory would nest the copy inside it; refuse instead.
      if [ -e "$2" ] || [ -L "$2" ]; then refuse "$2 appeared during the copy; the staged copy was left in $stage"; fi
      mv -n "$stage/$(basename "$2")" "$(dirname "$2")/"
      [ ! -e "$stage/$(basename "$2")" ] || refuse "$2 appeared during the copy; the staged copy was left in $stage"
      rmdir "$stage" 2>/dev/null || true
      xcode_matches "$2" "$3" "$4" || refuse "$2 is not Xcode $3 ($4) after the copy"
      say "copied: $2 ($3 $4); licence and first launch are sudo-plan steps" ;;
    candidate)
      mv "$stage/$3" "$stage/../$3.partial"
      rmdir "$stage" 2>/dev/null || true
      candidate_place "$2" "$3" "$4" ;;
    python)
      for entry in "$stage"/python-*; do mv -n "$entry" "$HOME/.local/"; done
      rmdir "$stage" 2>/dev/null || true
      python_link "~/.local/$(basename "$entry")" "$2" ;;
    rustup)
      mkdir -p "$HOME/.rustup/toolchains" "$HOME/.rustup/update-hashes"
      for entry in "$stage"/toolchains/* "$stage"/update-hashes/*; do
        [ -e "$entry" ] || continue
        local into; into="$HOME/.rustup/$(basename "$(dirname "$entry")")"
        if [ -e "$into/$(basename "$entry")" ]; then say "unchanged: $into/$(basename "$entry")"; else mv "$entry" "$into/"; say "copied: $(basename "$entry")"; fi
      done
      rm -rf "$stage"  # what is left are copies of toolchains this host already had
      ;;
    metal)
      local bundle; bundle=$(ls -d "$stage"/*.exportedBundle | tail -1)
      DEVELOPER_DIR="$2" xcodebuild -importComponent MetalToolchain -importPath "$bundle"
      DEVELOPER_DIR="$2" xcrun metal --version | head -1 ;;
    brew) say "staged $(ls "$stage" | wc -l | tr -d ' ') Homebrew downloads in $stage; the next brew install (fix or sudo-plan) uses them" ;;
  esac
}
