#!/usr/bin/env python3
"""No GitHub Actions job here selects a GitHub-hosted runner unless HOSTED_ALLOWED names it, with the reason.

Rulebook: Linux jobs run on Blacksmith ("just put it on blacksmith / 16vcpu blacksmiths do exist", Leo, 2026-10-27),
and no runs-on names a GitHub-hosted macOS label. Blacksmith installs on GitHub organizations only, so it serves
manaflow-ai/glaeda (the fleet fork) but not teamleaderleo/glaeda, a personal-account repository; and no owned runner
serves either repository, since both are public (see OWNED below). So:

- A job that can also run in the fork picks by owner, `${{ github.repository_owner == 'manaflow-ai' &&
  'blacksmith-<n>vcpu-ubuntu-2404' || 'ubuntu-24.04' }}` (macOS rows likewise, `blacksmith-6vcpu-macos-15`): Blacksmith
  there, the hosted image only here. That form, in runs-on or a matrix row, is the one hosted spelling accepted
  without an entry; OWNER_FORM is its reason. Verify (ci.yml) verifies every main head in the fork only, so here
  it runs just for this repository's own pull requests, whose heads the fork does not have.
- A job gated to this repository (`github.repository == 'teamleaderleo/glaeda'`), or one that measures or probes
  the hosted image itself, is listed in HOSTED_ALLOWED with its reason until the repository moves under an organization.

Our own runner labels (OWNED: cmux-lane-host-*, cmux-fleet-*, cmux-gcp-*, cmux-owned-*) are a finding in any job
that can run in manaflow-ai/glaeda or here, with no allowlist: both repositories are public, and our runner groups
refuse public repositories (the fork stays out of our
owned groups), so such a job queues forever beside idle runners. glaeda#51, 2026-12-06: #3295 moved the fork's Linux
jobs to cmux-lane-host-linux, and Verify run 47282127530 sat queued for days.
A job gated to a private home (`github.repository == 'manaflow-ai/cmux-ci'`) may name one.

Any other job that names a hosted label fails CI. An entry whose job no longer names one fails too, so the list only
shrinks. A runs-on or matrix value is read whole, and any expression in it other than the owner form (or `matrix.<axis>`
in runs-on) fails as well unless its job is listed: a variable, input or picker output could hold a hosted label the
text never shows.

The scan reads workflow text line by line, so it sees labels in `runs-on`, matrix rows (`runner: ubuntu-24.04`),
expression defaults (`vars.X || 'ubuntu-24.04'`) and arrays. Comments and `run:`, `name:` and `description:` text
are prose or shell, not runner selection, and are skipped.

Usage: glaeda_runner_labels.py [workflow files or directories]   (default: .github/workflows)
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

HOSTED = re.compile(
    r"(?<![A-Za-z0-9_-])("
    r"ubuntu-(?:latest|slim|\d{2}\.\d{2}(?:-arm)?)"
    r"|macos-(?:latest|\d+(?:-intel|-large|-xlarge|-arm64)?)"
    r"|windows-(?:latest|\d{4}(?:-arm)?|11-arm)"
    r")(?![A-Za-z0-9_.-])"
)
NON_RUNNER_KEY = re.compile(r"^\s*(?:-\s+)?(?:name|description|run)\s*:")
BLOCK_SCALAR = re.compile(r":\s*[|>][-+0-9]*\s*(?:#.*)?$")
JOB = re.compile(r"^  ([A-Za-z_][A-Za-z0-9_-]*)\s*:\s*(?:#.*)?$")
# Blacksmith in the manaflow-ai fork, the hosted image only in this personal-account repository. An expression in
# a runs-on or matrix value must be exactly this one (or, in runs-on, `matrix.<axis>`): a condition added in front
# (`github.event_name == 'push' && ...`) would send the fork to the hosted image too, and anything else (`vars`,
# `needs`, `inputs`, `format()`, `github.event...`) could resolve to a hosted label the text never shows.
OWNER_BODY = re.compile(
    r"\s*github\.repository_owner\s*==\s*'manaflow-ai'\s*&&\s*'blacksmith-[0-9]+vcpu-(?:ubuntu-2404|macos-[0-9.]+)'\s*\|\|\s*'[^']+'\s*",
    re.DOTALL)
MATRIX_BODY = re.compile(r"\s*matrix\.[A-Za-z_][A-Za-z0-9_-]*\s*", re.DOTALL)
EXPRESSION = re.compile(r"\$\{\{(.*?)\}\}", re.DOTALL)
# Our own runners' labels. Their groups refuse public repositories, so a job of this public repository (or its public
# fork) that names one never starts (glaeda#51); only a job gated to a private home may (PRIVATE_GATE).
OWNED = re.compile(r"(?<![A-Za-z0-9_-])cmux-(?:lane-host|fleet|gcp|owned)-[A-Za-z0-9_-]*")
PRIVATE_GATE = re.compile(r"github\.repository\s*==\s*'manaflow-ai/(?!glaeda')[A-Za-z0-9_.-]+'")
# A key whose value, and every line nested under it, selects a runner.
SELECTOR_KEY = re.compile(r"^(\s*)(?:-\s+)?(runs-on|matrix)\s*:(.*)$")

# Why the owner form may fall back to a hosted image: in teamleaderleo/glaeda only, for work whose commit exists only
# there (a pull request opened there). Every main head is verified in the fork (ci.yml), so no Verify job runs here
# on a push.
OWNER_FORM = ("falls back to GitHub-hosted only in teamleaderleo/glaeda, a personal-account repository that Blacksmith "
              "cannot serve, for a pull request opened there (its head is not in the fork), or for a push, dispatch or "
              "schedule in a workflow BEYOND_PR names; the fork runs the same job on Blacksmith, and verifies every main head")
# Owner-form workflows that still run here on a hosted image for something other than a pull request (a push to main,
# a dispatch or a schedule), with why: the fork keeps them disabled (mirror.yml keeps only ci.yml and itself enabled
# there), so that run can only happen here. The set only shrinks.
BEYOND_PR: dict[str, str] = {
    "bootstrap-compatibility.yml": "push to main: disabled in the fork; path-filtered contract test of the bootstrap "
                                   "profile mapper",
    "cultist-advisory.yml": "push to main: disabled in the fork; advisory, and its push run saves the pinned Cultist "
                            "binary cache this repository's pull requests restore",
    "fleet-candidate.yml": "dispatch: disabled in the fork; an operator's on-demand candidate bundle build",
    "github-resident-snapshot.yml": "push to main: disabled in the fork; path-filtered contract test of the resident "
                                    "snapshot",
    "linux-acceptance.yml": "dispatch: disabled in the fork; an operator's on-demand Linux acceptance run",
}
PERSONAL = ("runs only in teamleaderleo/glaeda, a personal-account repository: Blacksmith installs on organizations "
            "only and no owned runner serves it")
HOSTED_ON_PURPOSE = ("measures the developer loop on a GitHub-hosted runner, so the hosted image is the thing "
                     "measured; it is dispatched or runs on pull requests that change the benchmark")
HOSTED_PROBE = ("records evidence from a fresh GitHub-hosted Ubuntu 24.04 VM (GLAEDA_PROBE_PROVIDER=github-hosted-ubuntu): "
                "the hosted image, its preinstalled packages and cgroup layout, is the thing probed")
RELEASE = (PERSONAL + "; glaeda-update installs only releases whose build-provenance attestation names this "
           "repository's release.yml on main (SIGNER_WORKFLOW), so releases are built, attested and published here")
SYNC = (PERSONAL + "; it holds both repositories' write deploy keys (SYNC_UPSTREAM_DEPLOY_KEY, SYNC_MIRROR_DEPLOY_KEY) "
        "as this repository's secrets")
FORK_SECRET = ("runs only in manaflow-ai/glaeda and holds a write secret of the fork; secrets never run on third-party "
               "runners (Blacksmith), and our own runner groups refuse public repositories (glaeda#51), so GitHub's "
               "own runner, free for a public repository, runs it")
CHANNELS = (PERSONAL + "; it writes the ota-channels release assets of this repository with the job token, which "
            "the fork's mirror.yml copies")

# (workflow file, job id) -> why the job stays on a GitHub-hosted image.
HOSTED_ALLOWED: dict[tuple[str, str], str] = {
    ("control.yml", "control"): CHANNELS,
    ("developer-loop-benchmark.yml", "fresh-hosted"): HOSTED_ON_PURPOSE,
    ("mirror.yml", "mirror"): FORK_SECRET + " (MIRROR_DEPLOY_KEY)",
    ("sync-dispatch.yml", "dispatch"): FORK_SECRET + " (SYNC_DISPATCH_TOKEN)",
    ("developer-loop-benchmark.yml", "prepared-hosted"): HOSTED_ON_PURPOSE,
    ("podman-closure-probe.yml", "ubuntu-package"): HOSTED_PROBE,
    ("podman-container-closure-probe.yml", "ubuntu-container"): HOSTED_PROBE,
    ("promote.yml", "promote"): CHANNELS + " (stable.json), from the canary statuses hosts post here",
    ("release.yml", "build"): RELEASE + " (macOS row: the aarch64-apple-darwin target)",
    ("release.yml", "publish"): RELEASE,
    ("release.yml", "canary"): CHANNELS + " (canary.json), after publish",
    ("sync-main.yml", "sync"): SYNC,
}


def _strip_comment(line: str) -> str:
    match = re.search(r"(^|\s)#", line)
    return line[: match.start()] if match else line


def _selector_problem(key: str, text: str) -> bool:
    """Whether a runs-on or matrix value (its whole text, comments removed) can name a hosted or unreadable runner."""
    allowed = (OWNER_BODY, MATRIX_BODY) if key == "runs-on" else (OWNER_BODY,)
    rest = text
    for match in EXPRESSION.finditer(text):
        if not any(pattern.fullmatch(match.group(1)) for pattern in allowed):
            return True
        rest = rest.replace(match.group(0), "\0", 1)
    # An expression must be a whole label: `ubuntu-${{ matrix.version }}` composes a hosted one.
    if re.search(r"[^\s,\[\]\"'\0]\0|\0[^\s,\[\]\"'\0]", rest):
        return True
    return "${{" in rest or HOSTED.search(rest.replace("\0", " ")) is not None


def hosted_jobs(path: Path) -> dict[str, list[str]]:
    """job id -> lines in that job that name a hosted label or a runner this scan cannot read ('' = outside jobs).

    A runs-on or matrix value is read whole, with every line nested under its key (block scalars, lists, matrix
    rows, `name:` axes included), so an expression split over lines is judged as one. Elsewhere a line that names a
    hosted label counts, except comments and `run:`, `name:` and `description:` text, which are prose or shell.
    """
    found: dict[str, list[str]] = {}
    job = ""
    in_jobs = False
    block_indent = -1
    selector: tuple[str, int, int, list[str]] | None = None  # (key, key indent, first line, value lines)

    def close() -> None:
        nonlocal selector
        if selector is not None:
            key, _indent, first, lines = selector
            if _selector_problem(key, "\n".join(lines)):
                found.setdefault(job, []).append(f"{path.name}:{first}: {key}: {' '.join(lines).strip()}")
            selector = None

    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        indent = len(line) - len(line.lstrip())
        if selector is not None:
            if not line.strip() or line.lstrip().startswith("#") or indent > selector[1]:
                selector[3].append(_strip_comment(line))
                continue
            close()
        if block_indent >= 0:
            if line.strip() and indent <= block_indent:
                block_indent = -1
            else:
                continue
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if indent == 0:
            in_jobs = line.startswith("jobs:")
            job = ""
        elif in_jobs and (match := JOB.match(line)):
            job = match.group(1)
            continue
        if (match := SELECTOR_KEY.match(line)):
            selector = (match.group(2), indent, number, [_strip_comment(match.group(3))])
            continue
        if NON_RUNNER_KEY.match(line):
            if BLOCK_SCALAR.search(line):
                block_indent = indent
            continue
        if HOSTED.search(_strip_comment(line)):
            found.setdefault(job, []).append(f"{path.name}:{number}: {line.strip()}")
    close()
    return found


def owned_jobs(path: Path) -> dict[str, list[str]]:
    """job id -> runs-on or matrix lines in that job that name one of our own runner labels (OWNED), for every job not
    gated to a private home (PRIVATE_GATE in its `if:`). No allowlist: such a job never starts here or in the fork."""
    found: dict[str, list[str]] = {}
    gated: set[str] = set()
    job, in_jobs, key_indent, in_if = "", False, -1, False
    for number, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        line = _strip_comment(raw)
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip())
        if indent == 0:
            in_jobs, job = line.startswith("jobs:"), ""
            continue
        if in_jobs and (match := JOB.match(raw)):
            job, key_indent, in_if = match.group(1), -1, False
            continue
        if in_if and indent > 4:
            if PRIVATE_GATE.search(line):
                gated.add(job)
            continue
        in_if = False
        if indent == 4 and line.lstrip().startswith("if:"):
            in_if = True
            if PRIVATE_GATE.search(line):
                gated.add(job)
            continue
        if key_indent >= 0 and indent <= key_indent:
            key_indent = -1
        if (match := SELECTOR_KEY.match(line)):
            key_indent = indent
        if key_indent >= 0 and OWNED.search(line):
            found.setdefault(job, []).append(f"{path.name}:{number}: {line.strip()}")
    return {j: lines for j, lines in found.items() if j not in gated}


def repo_is_private(repository: str | None = None) -> bool:
    """True only when GitHub says this repository is private. Outsiders can open pull requests only against a public
    one, so the rule that our own runner labels never appear in a job (OWNED) is for public repositories; a private one
    (no outsider can hijack its runners) may name them. Fails closed to public: unset, unreadable or anything but an
    exact `true` is public."""
    import os
    import subprocess
    if repository is None:
        # In Actions the event payload says so with no token: the repository the run is in.
        try:
            import json
            event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text(encoding="utf-8"))
            if event.get("repository", {}).get("private") is True:
                return True
        except (KeyError, OSError, ValueError, AttributeError):
            pass
    repository = repository or os.environ.get("GITHUB_REPOSITORY", "")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        return False
    try:
        out = subprocess.run(["gh", "api", f"repos/{repository}", "--jq", ".private"], capture_output=True, text=True,
                             timeout=20, check=False)
    except (OSError, subprocess.SubprocessError):
        return False
    return out.returncode == 0 and out.stdout.strip() == "true"


def violations(paths: list[Path], allowed: dict[tuple[str, str], str] | None = None,
               private: bool | None = None) -> list[str]:
    allowed = HOSTED_ALLOWED if allowed is None else allowed
    private = repo_is_private() if private is None else private
    problems: list[str] = []
    seen: set[tuple[str, str]] = set()
    for path in paths:
        for job, lines in hosted_jobs(path).items():
            key = (path.name, job)
            if key in allowed and allowed[key].strip():
                seen.add(key)
                continue
            problems += [f"{line}  (job {job or '<outside jobs>'} is not in HOSTED_ALLOWED)" for line in lines]
    for path in paths:
        for job, lines in ({} if private else owned_jobs(path)).items():
            problems += [f"{line}  (job {job or '<outside jobs>'} names our own runner label; our groups refuse public "
                         "repositories, so it never starts: use the owner form with a blacksmith-<n>vcpu label, or "
                         "ubuntu-24.04 for a job that holds a secret; glaeda#51)" for line in lines]
    names = {path.name for path in paths}
    for key in sorted(set(allowed) - seen):
        if key[0] in names:
            problems.append(f"{key[0]}: job {key[1]} is in HOSTED_ALLOWED but names no GitHub-hosted label; "
                            "remove the entry")
    return problems


def workflow_files(args: list[str]) -> list[Path]:
    targets = [Path(a) for a in args] or [Path(__file__).resolve().parent.parent / ".github" / "workflows"]
    files: list[Path] = []
    for target in targets:
        if target.is_dir():
            files += sorted(p for p in target.iterdir() if p.suffix in (".yml", ".yaml"))
        else:
            files.append(target)
    return files


def main(argv: list[str]) -> int:
    problems = violations(workflow_files(argv))
    if problems:
        print("GitHub-hosted or unreadable runners outside HOSTED_ALLOWED (use a blacksmith-<n>vcpu-ubuntu-2404 label,")
        print("or the owner form for a job that also runs in teamleaderleo/glaeda):")
        print("\n".join(problems))
        return 1
    print(f"PASS: only the {len(HOSTED_ALLOWED)} allowlisted jobs name a GitHub-hosted runner:")
    for (name, job), reason in sorted(HOSTED_ALLOWED.items()):
        print(f"  {name}:{job}: {reason}")
    print(f"  owner-form jobs: {OWNER_FORM}")
    for name, reason in sorted(BEYOND_PR.items()):
        print(f"  {name}, beyond pull requests: {reason}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
