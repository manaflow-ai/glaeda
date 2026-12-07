#!/usr/bin/env python3
"""Tests for glaeda_runner_labels: what it refuses and accepts, and that this repository's workflows pass."""
from __future__ import annotations

import sys
import tempfile
import re
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import glaeda_runner_labels as rl  # noqa: E402

HEAD = "name: x\non: push\njobs:\n"


def check(body: str, allowed: dict[tuple[str, str], str] | None = None, private: bool = False) -> list[str]:
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "w.yml"
        path.write_text(HEAD + body, encoding="utf-8")
        return rl.violations([path], allowed or {}, private)


class Refuses(unittest.TestCase):
    def test_hosted_labels_in_every_spelling(self) -> None:
        for runs_on in (
            "    runs-on: ubuntu-latest\n",
            "    runs-on: ubuntu-24.04\n",
            "    runs-on: ubuntu-22.04\n",
            "    runs-on: [ubuntu-24.04-arm]\n",
            "    runs-on: ${{ vars.LINUX_RUNNER || 'ubuntu-24.04' }}\n",
            "    runs-on: macos-15\n",
            "    runs-on: macos-latest\n",
            "    runs-on: windows-2025\n",
            "    runs-on: ubuntu-slim\n",
        ):
            with self.subTest(runs_on=runs_on):
                self.assertTrue(check("  a:\n" + runs_on + "    steps: [{run: true}]\n"))

    def test_a_runner_the_text_cannot_show_is_refused(self) -> None:
        for runs_on in (
            "    runs-on: ${{ vars.LINUX_RUNNER }}\n",
            "    runs-on: ${{ vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}\n",
            "    runs-on: ${{ inputs.runner }}\n",
            "    runs-on: ${{ fromJSON(needs.pick.outputs.labels) }}\n",
            "    strategy:\n      matrix: ${{ fromJSON(needs.pick.outputs.matrix) }}\n",
            "    runs-on: ${{ vars['LINUX_RUNNER'] }}\n",
            "    runs-on: ${{ VARS.LINUX_RUNNER }}\n",
            "    runs-on: >-\n      ${{ vars.LINUX_RUNNER\n      || 'blacksmith-4vcpu-ubuntu-2404' }}\n",
            "    runs-on:\n      - ${{ inputs.runner }}\n",
            "    strategy:\n      matrix:\n        os: ${{ fromJSON(inputs.oses) }}\n    runs-on: ${{ matrix.os }}\n",
            "    strategy:\n      matrix:\n        include:\n          - os: ${{ vars.OS }}\n    runs-on: ${{ matrix.os }}\n",
            "    strategy:\n      matrix:\n        name: [ubuntu-latest]\n    runs-on: ${{ matrix.name }}\n",
            "    strategy:\n      matrix:\n        include:\n          - run: ubuntu-24.04\n    runs-on: ${{ matrix.run }}\n",
            "    runs-on: >-\n      ${{ vars\n      ['LINUX_RUNNER'] }}\n",
            "    runs-on: ${{ format('ubuntu-{0}', 'latest') }}\n",
            "    runs-on: ${{ github.event.client_payload.runner }}\n",
            "    runs-on: ${{ matrix.os || 'ubuntu-latest' }}\n",
            "    runs-on: [self-hosted, ubuntu-24.04]\n",
            "    strategy:\n      matrix:\n        version: ['22.04', '24.04']\n    runs-on: ubuntu-${{ matrix.version }}\n",
            "    runs-on: [\"${{ matrix.os }}-arm\"]\n",
        ):
            with self.subTest(runs_on=runs_on):
                self.assertTrue(check("  a:\n" + runs_on + "    steps: [{run: true}]\n"))

    def test_a_picker_that_emits_a_hosted_label_is_refused(self) -> None:
        body = ("  pick:\n    runs-on: blacksmith-4vcpu-ubuntu-2404\n    outputs:\n"
                "      runner: ${{ steps.pick.outputs.runner }}\n    steps:\n      - id: pick\n        run: |\n"
                "          echo runner=ubuntu-latest >> \"$GITHUB_OUTPUT\"\n"
                "  test:\n    needs: pick\n    runs-on: ${{ needs.pick.outputs.runner }}\n")
        problems = check(body)
        self.assertTrue(any("job test" in p for p in problems), problems)

    def test_the_owner_form_must_send_the_fork_to_blacksmith(self) -> None:
        for runs_on in (
            "    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'cmux-lane-host-linux' || 'ubuntu-24.04' }}\n",
            "    runs-on: ${{ github.repository_owner == 'someone' && 'blacksmith-4vcpu-ubuntu-2404' || 'ubuntu-24.04' }}\n",
            "    runs-on: ${{ github.repository_owner == 'manaflow-ai' && 'ubuntu-latest' || 'ubuntu-24.04' }}\n",
            "    runs-on: ${{ github.event_name == 'push' && github.repository_owner == 'manaflow-ai'"
            " && 'blacksmith-4vcpu-ubuntu-2404' || 'ubuntu-24.04' }}\n",
        ):
            with self.subTest(runs_on=runs_on):
                self.assertTrue(check("  a:\n" + runs_on))

    def test_matrix_row_counts_for_its_job(self) -> None:
        body = ("  a:\n    strategy:\n      matrix:\n        include:\n          - runner: ubuntu-24.04\n"
                "    runs-on: ${{ matrix.runner }}\n    steps: [{run: true}]\n")
        self.assertIn("job a", check(body)[0])

    def test_allowlist_is_per_job_and_needs_a_reason(self) -> None:
        body = "  a:\n    runs-on: ubuntu-24.04\n  b:\n    runs-on: ubuntu-24.04\n"
        problems = check(body, {("w.yml", "a"): "a reason"})
        self.assertEqual(len(problems), 1)
        self.assertIn("job b", problems[0])
        self.assertTrue(check("  a:\n    runs-on: ubuntu-24.04\n", {("w.yml", "a"): " "}))

    def test_stale_allowlist_entry(self) -> None:
        problems = check("  a:\n    runs-on: blacksmith-4vcpu-ubuntu-2404\n", {("w.yml", "a"): "a reason"})
        self.assertEqual(len(problems), 1)
        self.assertIn("names no GitHub-hosted label", problems[0])


class Accepts(unittest.TestCase):
    def test_blacksmith_owned_comments_and_shell(self) -> None:
        body = (
            "  a:\n"
            "    runs-on: blacksmith-4vcpu-ubuntu-2404\n"
            "  b:\n"
            "    runs-on: blacksmith-16vcpu-ubuntu-2404-arm  # was ubuntu-24.04\n"
            "  d:\n"
            "    runs-on: ${{ github.repository_owner == 'manaflow-ai' && 'blacksmith-16vcpu-ubuntu-2404' || 'ubuntu-24.04' }}\n"
            "  e:\n"
            "    strategy:\n      matrix:\n        include:\n"
            "          - runner: \"${{ github.repository_owner == 'manaflow-ai' && 'blacksmith-6vcpu-macos-15' || 'macos-15' }}\"\n"
            "    runs-on: ${{ matrix.runner }}\n"
            "  c:\n"
            "    name: compare with ubuntu-24.04\n"
            "    runs-on: glaeda-owned-linux\n"
            "    steps:\n"
            "      - run: echo ubuntu-latest\n"
            "      - run: |\n"
            "          echo macos-15\n"
            "          echo ubuntu-24.04\n"
            "      # runs-on: ubuntu-latest was the old label\n"
        )
        self.assertEqual(check(body), [])


class PrivateExemption(unittest.TestCase):
    # coordinator, quoting Leo: "For these approvals, I mostly want to just make sure no outsiders can somehow hijack
    # the things." Outsiders open pull requests only on a public repository, so a private one may name our labels.
    BODY = "  d:\n    runs-on: cmux-fleet-linux-x64\n"

    def test_a_private_repository_may_name_our_labels_and_a_public_one_may_not(self) -> None:
        self.assertEqual(check(self.BODY, private=True), [])
        self.assertTrue(check(self.BODY, private=False))

    def test_visibility_fails_closed_to_public(self) -> None:
        import os
        from unittest import mock
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertFalse(rl.repo_is_private())
            self.assertFalse(rl.repo_is_private(""))
        self.assertFalse(rl.repo_is_private("not a repo; rm"))
        self.assertFalse(rl.repo_is_private("manaflow-ai/this-repo-does-not-exist-0"))


class OwnedLabel(unittest.TestCase):
    """glaeda#51, 2026-12-06: the fork's Verify (run 47282127530) queued for days on cmux-lane-host-linux while four
    such runners sat idle: our runner groups refuse public repositories. Leo: put them on Blacksmith."""

    def test_our_own_label_in_a_public_job_never_starts(self) -> None:
        for body in (
            "  d:\n    runs-on: ${{ github.repository_owner == 'manaflow-ai' && 'cmux-lane-host-linux' || 'ubuntu-24.04' }}\n",
            "  d:\n    if: github.repository == 'manaflow-ai/glaeda'\n    runs-on: cmux-lane-host-linux\n",
            "  d:\n    runs-on: [self-hosted, cmux-fleet-linux-x64]\n",
            "  d:\n    strategy:\n      matrix:\n        include:\n          - runner: cmux-gcp-gate-jit-x64\n"
            "    runs-on: ${{ matrix.runner }}\n",
        ):
            with self.subTest(body=body):
                self.assertTrue(any("our own runner label" in p for p in check(body)), check(body))
        # an allowlist entry never excuses it
        body = "  d:\n    runs-on: cmux-lane-host-linux\n"
        self.assertEqual(len(check(body, {("w.yml", "d"): "reason"})), 2)  # the finding, and the stale entry

    def test_a_job_gated_to_a_private_home_may_name_one(self) -> None:
        body = ("  p:\n    needs: build\n    runs-on: cmux-fleet-linux-x64\n"
                "    if: github.repository == 'manaflow-ai/cmux-ci' && github.ref == 'refs/heads/main'\n"
                "    steps:\n      - run: echo cmux-fleet-linux-x64\n")
        self.assertEqual(check(body), [])

    def test_the_owner_form_takes_blacksmith_linux(self) -> None:
        body = "  d:\n    runs-on: ${{ github.repository_owner == 'manaflow-ai' && 'blacksmith-4vcpu-ubuntu-2404' || 'ubuntu-24.04' }}\n"
        self.assertEqual(check(body), [])

    def test_no_workflow_names_our_label_where_it_cannot_run(self) -> None:
        if rl.repo_is_private():
            self.skipTest("a private repository may name its own labels")
        for path in rl.workflow_files([]):
            with self.subTest(path=path.name):
                self.assertEqual(rl.owned_jobs(path), {})


class Repository(unittest.TestCase):
    def test_workflows_pass(self) -> None:
        self.assertEqual(rl.violations(rl.workflow_files([])), [])

    def test_every_allowlist_entry_has_a_reason(self) -> None:
        for key, reason in rl.HOSTED_ALLOWED.items():
            self.assertTrue(reason.strip(), key)

    def test_jobs_in_the_fleet_fork_run_on_blacksmith(self) -> None:
        # manaflow-ai/glaeda is an organization repository with Blacksmith installed, so a job that runs only
        # there never takes a hosted image, and every allowlisted job is one the fork never runs or a macOS row.
        for path in rl.workflow_files([]):
            text = path.read_text(encoding="utf-8")
            if "github.repository == 'manaflow-ai/glaeda'" in text:
                # a job holding a fork secret runs on GitHub's own runner, never third-party (FORK_SECRET)
                rest = {j for j in rl.hosted_jobs(path)
                        if not rl.HOSTED_ALLOWED.get((path.name, j), "").startswith(rl.FORK_SECRET)}
                self.assertEqual(rest, set(), path.name)

    def test_an_allowlisted_job_never_runs_in_the_fleet_fork(self) -> None:
        # The fork has Blacksmith, so an entry is gated to this repository, measures the hosted image, or holds a fork
        # secret (FORK_SECRET), which never runs on Blacksmith.
        for (name, job), reason in rl.HOSTED_ALLOWED.items():
            with self.subTest(job=f"{name}:{job}"):
                text = (rl.workflow_files([])[0].parent / name).read_text(encoding="utf-8")
                gated = "github.repository == 'teamleaderleo/glaeda'" in text
                fork_secret = reason.startswith(rl.FORK_SECRET) and "github.repository == 'manaflow-ai/glaeda'" in text
                self.assertTrue(gated or fork_secret or reason in (rl.HOSTED_ON_PURPOSE, rl.HOSTED_PROBE), reason)

    def test_every_main_head_is_verified_in_the_fork_and_not_here(self) -> None:
        # The fork's Verify at a commit is its check of record in both repositories (scripts/glaeda-gh
        # CHECKS_OF_RECORD): a push to main runs Verify on Blacksmith there and runs no hosted copy here.
        text = (rl.workflow_files([])[0].parent / "ci.yml").read_text(encoding="utf-8")
        # A gate that wraps over several lines is the same gate: matching only `^    if: ...}}$` read a wrapped
        # one as no gate at all, so a reformat of the two roots emptied `roots` instead of checking them.
        gates = re.findall(r"^    if: \$\{\{(.*?)\}\}$", text, re.M | re.S)
        roots = [g for g in gates if "github.event_name == 'pull_request' ||" in g]
        self.assertEqual(len(roots), 2, gates)  # changes, and ci-status (always())
        for gate in roots:
            self.assertIn("github.repository == 'manaflow-ai/glaeda'", gate)
            self.assertNotIn("teamleaderleo", gate)
        self.assertIn("push:", text.split("permissions:")[0])

    def test_the_owner_form_has_a_reason(self) -> None:
        self.assertIn("pull request opened there", rl.OWNER_FORM)

    def test_only_beyond_pr_workflows_run_hosted_beyond_pull_requests(self) -> None:
        # An owner-form job runs on a hosted image here for every trigger its workflow has. Pull requests opened here
        # are OWNER_FORM's case; a push, dispatch or schedule here is allowed only for a BEYOND_PR workflow, with its
        # reason, unless the workflow is gated to the fork (Verify). The set only shrinks.
        here = set()
        for path in rl.workflow_files([]):
            text = path.read_text(encoding="utf-8")
            trigger = text.split("\njobs:")[0]
            others = re.findall(r"^  (push|workflow_dispatch|schedule|workflow_run|repository_dispatch|release):", trigger, re.M)
            if not others or "github.repository_owner == 'manaflow-ai' &&" not in text:
                continue
            if "github.repository == 'manaflow-ai/glaeda'" in text:
                continue
            here.add(path.name)
        self.assertEqual(here, set(rl.BEYOND_PR))
        for name, reason in rl.BEYOND_PR.items():
            self.assertTrue(reason.strip(), name)


if __name__ == "__main__":
    unittest.main()
