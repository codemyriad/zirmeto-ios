#!/usr/bin/env python3
"""Verify CI self-hosted macOS runner selection enforces the 4-event trusted allow-list."""

from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import tempfile
import textwrap
import unittest
from types import SimpleNamespace

ROOT = pathlib.Path(__file__).resolve().parent.parent
WORKFLOWS = ROOT / ".github/workflows"
CM_MAC_M4 = ["self-hosted", "macOS", "ARM64", "cm-mac-m4"]
EVENT_ALLOWLIST = (
    r"\(github\.event_name == 'push' \|\| github\.event_name == 'schedule' \|\| "
    r"github\.event_name == 'workflow_dispatch' \|\| "
    r"\(github\.event_name == 'pull_request' && "
    r"github\.event\.pull_request\.head\.repo\.full_name == github\.repository\)\)"
)
RUNNER_SELECTOR = re.compile(
    rf"^\$\{{\{{ {EVENT_ALLOWLIST} && vars\.CM_MAC_RUNNER == 'cm-mac-m4' && "
    r"fromJSON\('(?P<labels>\[\"self-hosted\",\"macOS\",\"ARM64\",\"cm-mac-m4\"\])'\) \|\| "
    r"'(?P<default>xcode-27)' \}\}$"
)
HOSTED_IMAGE = re.compile(r"^(?:ubuntu|macos|windows|xcode)-[0-9a-z.-]+$")


class _CIString(str):
    """GitHub Actions string comparison (`==` / `!=`) is case-insensitive."""

    def __eq__(self, other: object) -> bool:
        return isinstance(other, str) and self.casefold() == other.casefold()

    def __ne__(self, other: object) -> bool:
        return not self.__eq__(other)


class _NullContext:
    """GitHub Actions dereferences missing/null context properties to null instead of raising."""

    def __getattr__(self, _name: str) -> _NullContext:
        return self

    def __bool__(self) -> bool:
        return False


_NULL = _NullContext()


def job_runs_on_values():
    for workflow in sorted(WORKFLOWS.glob("*.yml")):
        text = workflow.read_text(encoding="utf-8")
        if "\njobs:\n" not in text:
            continue
        body = text.split("\njobs:\n", 1)[1]
        for block in re.split(r"\n(?=  [A-Za-z0-9_-]+:\n)", "\n" + body):
            job_match = re.match(r"\s*([A-Za-z0-9_-]+):\n", block)
            if not job_match:
                continue
            lines = block.splitlines()
            for i, line in enumerate(lines):
                if match := re.match(r"^    runs-on:(.*)$", line):
                    value = [match.group(1).strip()]
                    for following in lines[i + 1 :]:
                        if not following.startswith("      "):
                            break
                        value.append(following.strip())
                    yield workflow.name, job_match.group(1), "\n".join(v for v in value if v)


def select_runner(
    runs_on: str,
    variables: dict[str, str],
    *,
    event_name: str = "push",
    head_repo: str | None = "codemyriad/zirmeto-ios",
    repository: str = "codemyriad/zirmeto-ios",
):
    if not (runs_on.startswith("${{") and runs_on.endswith("}}")):
        return runs_on
    expr = runs_on.removeprefix("${{").removesuffix("}}").strip()
    expr = expr.replace("&&", " and ").replace("||", " or ")
    repo_obj = _NULL if head_repo is None else SimpleNamespace(full_name=_CIString(head_repo))
    event = SimpleNamespace(pull_request=SimpleNamespace(head=SimpleNamespace(repo=repo_obj)))
    github = SimpleNamespace(
        event_name=_CIString(event_name),
        repository=_CIString(repository),
        event=event if event_name in ("pull_request", "pull_request_target") else _NULL,
    )
    vars_ns = SimpleNamespace(CM_MAC_RUNNER=_CIString(variables.get("CM_MAC_RUNNER") or ""))
    return eval(expr, {"__builtins__": {}}, {"github": github, "vars": vars_ns, "fromJSON": json.loads})


def extract_pull_request_paths(text: str) -> list[str]:
    on_block = re.split(r"\n(?=[A-Za-z0-9_-]+:)", text.split("\non:\n", 1)[1], maxsplit=1)[0]
    pr_match = re.search(r"(?m)^  pull_request:\n((?:    .*\n?)*)", on_block)
    if not pr_match:
        return []
    pr_block = pr_match.group(1)
    paths_match = re.search(r"(?m)^    paths:\n((?:      - .*\n?)+)", pr_block)
    if not paths_match:
        return []
    return [
        line.strip().removeprefix("- ").strip().strip("'\"")
        for line in paths_match.group(1).splitlines()
        if line.strip().startswith("- ")
    ]


def eval_gha_expr(
    expr: str,
    *,
    event_name: str,
    action: str = "",
    added_label: str = "",
    labels: tuple[str, ...] = (),
    pr_number: int = 123,
    run_id: int = 999,
    needs_results: dict[str, str] | None = None,
):
    py_expr = expr.replace("&&", " and ").replace("||", " or ")
    py_expr = re.sub(r"!(?!=)", "not ", py_expr)
    py_expr = py_expr.replace("github.event.pull_request.labels.*.name", "pr_label_names")
    pr = SimpleNamespace(number=pr_number) if event_name == "pull_request" else _NULL
    label_obj = SimpleNamespace(name=_CIString(added_label)) if added_label else _NULL
    event = SimpleNamespace(
        action=_CIString(action) if action else _NULL,
        label=label_obj,
        pull_request=pr,
    )
    github = SimpleNamespace(
        event_name=_CIString(event_name),
        run_id=run_id,
        event=event if event_name == "pull_request" else _NULL,
    )
    needs_ns = SimpleNamespace(
        **{k.replace("-", "_"): SimpleNamespace(result=_CIString(v)) for k, v in (needs_results or {}).items()}
    )
    py_expr = re.sub(
        r"needs\.([A-Za-z0-9_-]+)\.result",
        lambda m: f"needs.{m.group(1).replace('-', '_')}.result",
        py_expr,
    )

    def contains(haystack, needle):
        if haystack is _NULL:
            return False
        return any(_CIString(item) == needle for item in haystack)

    env = {
        "github": github,
        "needs": needs_ns,
        "pr_label_names": tuple(_CIString(lbl) for lbl in labels) if event_name == "pull_request" else _NULL,
        "contains": contains,
        "format": lambda fmt, *args: fmt.format(*args),
        "always": lambda: True,
        "cancelled": lambda: False,
        "failure": lambda: any(v == "failure" for v in (needs_results or {}).values()),
        "success": lambda: all(v == "success" for v in (needs_results or {}).values()),
    }
    return eval(py_expr, {"__builtins__": {}}, env)


class CiRunnerSelectionTests(unittest.TestCase):
    def test_simulator_cadence_and_ios18_modes(self):
        text = (WORKFLOWS / "simulator-gate.yml").read_text()
        triggers = text.split("\non:\n", 1)[1].split("\nconcurrency:", 1)[0]
        self.assertNotIn("\n  push:", triggers)
        self.assertIn("types: [opened, synchronize, reopened, labeled]", triggers)
        self.assertIn("schedule:\n    - cron:", triggers)
        self.assertIn("workflow_dispatch:", triggers)
        # Main CI remains exact-head evidence for release; simulator cadence does not change it.
        self.assertIn("\n  push:\n    branches: [main]\n", (WORKFLOWS / "ci.yml").read_text())
        mode = re.search(r"ZIRMETO_IOS18: \$\{\{ (.+) \}\}", text).group(1)
        mode = mode.replace("github.event.pull_request.labels.*.name", "labels")
        mode = mode.replace("&&", " and ").replace("||", " or ")
        guard = re.search(r"(?m)^    if: (.+)$", text).group(1).replace("&&", " and ").replace("||", " or ")
        guard = re.sub(r"!(?!=)", "not ", guard)
        guard = guard.replace("github.event.pull_request.labels.*.name", "labels")
        for event in ["pull_request", "schedule", "workflow_dispatch"]:
            for action, added in [("opened", ""), ("synchronize", ""), ("reopened", ""),
                                  ("labeled", "full-ci"), ("labeled", "unrelated")]:
                for labels in [[], ["full-ci"]]:
                    github = SimpleNamespace(event_name=event, repository="codemyriad/zirmeto-ios",
                        ref="refs/heads/main", event=SimpleNamespace(action=action,
                        label=SimpleNamespace(name=added), pull_request=SimpleNamespace(
                        head=SimpleNamespace(repo=SimpleNamespace(full_name="codemyriad/zirmeto-ios")))))
                    with self.subTest(event=event, action=action, added=added, labels=labels):
                        self.assertEqual(eval(mode, {"__builtins__": {}}, dict(github=github, labels=labels,
                            contains=lambda values, value: value in values)),
                            "full" if event != "pull_request" or "full-ci" in labels else "smoke")
                        self.assertEqual(bool(eval(guard, {"__builtins__": {}}, dict(
                            github=github, labels=labels, contains=lambda values, value: value in values))),
                            event != "pull_request" or (
                                (action != "labeled" or added == "full-ci") and
                                (action != "opened" or "full-ci" not in labels)))

    def test_simulator_gate_aligns_pr_paths_and_concurrency_with_ci(self):
        ci_text = (WORKFLOWS / "ci.yml").read_text(encoding="utf-8")
        gate_text = (WORKFLOWS / "simulator-gate.yml").read_text(encoding="utf-8")

        ci_paths = extract_pull_request_paths(ci_text)
        gate_paths = extract_pull_request_paths(gate_text)
        self.assertTrue(ci_paths, "ci.yml must define pull_request.paths")
        self.assertEqual(gate_paths, ci_paths, "simulator-gate.yml pull_request.paths must stay aligned with ci.yml")
        self.assertFalse(
            any(path.startswith("docs/") for path in gate_paths),
            "docs/screenshot-only PRs must not trigger simulator-gate.yml",
        )

        ci_group_expr = re.search(r"(?m)^  group: ci-\$\{\{ (.+) \}\}$", ci_text).group(1)
        gate_group_match = re.search(r"(?m)^  group: simulator-gate-\$\{\{ (.+) \}\}$", gate_text)
        self.assertIsNotNone(gate_group_match, "simulator-gate.yml must define a simulator-gate- concurrency group")
        gate_group_expr = gate_group_match.group(1)
        self.assertEqual(gate_group_expr, ci_group_expr)

        ci_cancel_expr = re.search(r"(?m)^  cancel-in-progress: \$\{\{ (.+) \}\}$", ci_text).group(1)
        gate_cancel_match = re.search(r"(?m)^  cancel-in-progress: \$\{\{ (.+) \}\}$", gate_text)
        self.assertIsNotNone(gate_cancel_match, "simulator-gate.yml must define cancel-in-progress")
        gate_cancel_expr = gate_cancel_match.group(1)
        self.assertEqual(gate_cancel_expr, ci_cancel_expr)

        for action in ("opened", "synchronize", "reopened"):
            with self.subTest(event="pull_request", action=action):
                self.assertEqual(
                    "simulator-gate-" + eval_gha_expr(gate_group_expr, event_name="pull_request", action=action),
                    "simulator-gate-pr-123",
                )
                self.assertTrue(bool(eval_gha_expr(gate_cancel_expr, event_name="pull_request", action=action)))

        for added_label in ("full-ci", "docs"):
            with self.subTest(event="pull_request", action="labeled", label=added_label):
                self.assertEqual(
                    "simulator-gate-"
                    + eval_gha_expr(
                        gate_group_expr,
                        event_name="pull_request",
                        action="labeled",
                        added_label=added_label,
                        run_id=777,
                    ),
                    "simulator-gate-pr-123-label-777",
                )
                self.assertFalse(
                    bool(
                        eval_gha_expr(
                            gate_cancel_expr,
                            event_name="pull_request",
                            action="labeled",
                            added_label=added_label,
                        )
                    )
                )

        for event_name in ("schedule", "workflow_dispatch"):
            with self.subTest(event=event_name):
                self.assertEqual(
                    "simulator-gate-" + eval_gha_expr(gate_group_expr, event_name=event_name, run_id=555),
                    "simulator-gate-run-555",
                )
                self.assertFalse(bool(eval_gha_expr(gate_cancel_expr, event_name=event_name)))

    def test_every_runs_on_is_a_hosted_image_or_the_guarded_selector(self):
        seen = list(job_runs_on_values())
        self.assertEqual(
            [(wf, job) for wf, job, _ in seen],
            [
                ("ci.yml", "harness"),
                ("ci.yml", "fast-and-build"),
                ("daily-testflight.yml", "testflight"),
                ("screenshot-refresh.yml", "gate"),
                ("screenshot-refresh.yml", "refresh"),
                ("screenshot-refresh.yml", "publish"),
                ("screenshots.yml", "screenshots"),
                ("simulator-gate.yml", "simulator-gate"),
            ],
        )
        for wf, job, value in seen:
            with self.subTest(workflow=wf, job=job):
                if (wf, job) == ("daily-testflight.yml", "testflight"):
                    self.assertEqual(value, "[self-hosted, macOS, ARM64, zirmeto-ios-release-drmeyers]")
                elif (wf, job) in {("simulator-gate.yml", "simulator-gate"), ("screenshots.yml", "screenshots")}:
                    self.assertEqual(value, "[self-hosted, macOS, ARM64, cm-mac-m4]")
                elif (wf, job) == ("screenshot-refresh.yml", "refresh"):
                    self.assertEqual(value, "${{ fromJSON(needs.gate.outputs.runs_on) }}")
                else:
                    self.assertTrue(HOSTED_IMAGE.match(value) or RUNNER_SELECTOR.match(value), value)
                self.assertNotIn("fromJSON(vars", value)

    def test_screenshot_refresh_runs_only_on_main_schedule_or_dispatch(self):
        text = (WORKFLOWS / "screenshot-refresh.yml").read_text(encoding="utf-8")
        triggers = text.split("\non:\n", 1)[1].split("\npermissions:", 1)[0]
        self.assertIn("schedule:\n    - cron:", triggers)
        self.assertIn("workflow_dispatch:", triggers)
        self.assertNotIn("pull_request", triggers)
        self.assertIn("if: github.ref == 'refs/heads/main'", text)
        apps = json.loads((ROOT / ".github/screenshot-refresh/apps.json").read_text(encoding="utf-8"))
        self.assertEqual(apps["apps"]["ios"]["runs_on"], CM_MAC_M4)

    def test_screenshots_job_runs_only_for_same_repo_label_or_dispatch_on_main(self):
        text = (WORKFLOWS / "screenshots.yml").read_text()
        guard = re.search(r"(?m)^    if: (.+)$", text).group(1).replace("&&", " and ").replace("||", " or ")
        self.assertNotIn("pull_request_target:", text)
        self.assertIn("contents: read", text)
        for event in ["push", "workflow_dispatch", "pull_request", "schedule", "pull_request_target"]:
            for repo in ["codemyriad/zirmeto-ios", "fork/zirmeto-ios"]:
                for head in ["codemyriad/zirmeto-ios", "fork/zirmeto-ios"]:
                    for label in ["screenshots", "full-ci"]:
                        for ref in ["refs/heads/main", "refs/heads/feature"]:
                            github = SimpleNamespace(event_name=event, repository=repo, ref=ref, event=SimpleNamespace(
                                label=SimpleNamespace(name=label),
                                pull_request=SimpleNamespace(head=SimpleNamespace(repo=SimpleNamespace(full_name=head)))))
                            expected = repo == "codemyriad/zirmeto-ios" and (
                                (event == "workflow_dispatch" and ref == "refs/heads/main") or
                                (event == "pull_request" and label == "screenshots" and head == repo))
                            with self.subTest(event=event, repo=repo, head=head, label=label, ref=ref):
                                self.assertEqual(bool(eval(guard, {"__builtins__": {}}, dict(github=github))), expected)

    def test_simulator_job_rejects_forks_and_untrusted_events_before_checkout(self):
        text = (WORKFLOWS / "simulator-gate.yml").read_text()
        guard = re.search(r"(?m)^    if: (.+)$", text).group(1).replace("&&", " and ").replace("||", " or ")
        guard = re.sub(r"!(?!=)", "not ", guard)
        guard = guard.replace("github.event.pull_request.labels.*.name", "labels")
        self.assertNotIn("pull_request_target:", text)
        for event in ["push", "workflow_dispatch", "pull_request", "schedule", "pull_request_target", "workflow_run", "issue_comment"]:
            for repo in ["codemyriad/zirmeto-ios", "fork/zirmeto-ios"]:
                for head in ["codemyriad/zirmeto-ios", "fork/zirmeto-ios", "", None]:
                    for ref in ["refs/heads/main", "refs/heads/feature", "refs/pull/123/merge"]:
                        metadata = _NULL if head is None else SimpleNamespace(full_name=head)
                        payload = SimpleNamespace(pull_request=SimpleNamespace(head=SimpleNamespace(repo=metadata)),
                                                  action="synchronize", label=_NULL)
                        github = SimpleNamespace(event_name=event, repository=repo, ref=ref,
                                                 event=payload if event in ("pull_request", "pull_request_target") else _NULL)
                        expected = repo == "codemyriad/zirmeto-ios" and (
                            (event == "pull_request" and head == repo) or
                            (event in ("schedule", "workflow_dispatch") and ref == "refs/heads/main"))
                        with self.subTest(event=event, repo=repo, head=head, ref=ref):
                            self.assertEqual(bool(eval(guard, {"__builtins__": {}}, {"github": github})), expected)

    def test_simulator_gate_keeps_coverage_and_has_no_release_or_status_privileges(self):
        text = (WORKFLOWS / "simulator-gate.yml").read_text()
        self.assertRegex(text, r"(?m)^permissions:\n  contents: read\n")
        for prohibited in ["secrets.", "GH_TOKEN:", "GITHUB_TOKEN:", "statuses: write", "id-token:",
                           "altool", "testflight.py", "archive.py", "-allowProvisioningUpdates", "security ", "sudo "]:
            self.assertNotIn(prohibited, text)
        for line in ["ZIRMETO_POST_STATUS: '0'", "ZIRMETO_CONFORMANCE_REQUIRED: '1'",
                     "ZIRMETO_UI_IPAD: '1'", "ZIRMETO_KEEP_SIMS: '0'", "fetch-depth: 0"]:
            self.assertIn(line, text)
        self.assertEqual(text.count("persist-credentials: false"), 2)
        self.assertIn("github.event.pull_request.head.sha || github.sha", text)
        self.assertIn("printf 'ZIRMETO_SIM_PREFIX=ts-ci-ios-%s\\n'", text)
        self.assertIn('"$RUNNER_NAME" >> "$GITHUB_ENV"', text)
        self.assertIn("always() && env.ZIRMETO_SIM_PREFIX != ''", text)
        self.assertIn("exec scripts/simulator-gate.sh run", text)
        self.assertIn("run: scripts/simulator-gate.sh clean", text)
        self.assertIn("ZIRMETO_GATE_OWNER_FILE=", text)
        self.assertNotIn("-only-testing", text)
        self.assertNotIn("ZIRMETO_IOS18_RUNTIME:", text)
        self.assertRegex(text, r"(?s)Remove only this run's simulator clones\n        if: always\(\).*?scripts/simulator-gate.sh clean")
        self.assertRegex(text, r"(?s)actions/upload-artifact@v7\n        if: always\(\).*?test-logs\*")

    def test_simulator_prefix_belongs_to_one_rented_runner_service(self):
        text = (WORKFLOWS / "simulator-gate.yml").read_text()
        # A legacy PR script trusts the worker count as a number in awk.
        self.assertEqual(re.findall(r"(?m)^\s*ZIRMETO_UI_WORKERS: (.*)$", text), ["'0'"])
        self.assertNotIn("ZIRMETO_UI_WORKERS=", text)
        block = re.search(r"Identify rented iOS runner\n        run: \|\n((?:          .*\n)+)", text).group(1)
        script = textwrap.dedent(block)
        with tempfile.TemporaryDirectory() as directory:
            probe = pathlib.Path(directory) / "sysctl"
            probe.write_text('#!/bin/sh\n[ "$*" = "-n hw.memsize" ] && [ -n "$RAM" ] || exit 1\necho "$RAM"\n')
            probe.chmod(0o755)
            for runner, ram, paired in [
                ("scw32-ios-1", "34359738368", True), ("scw32-ios-2", "34359738368", True),
                ("scw32-ios-1", "17179869184", False), ("scw32-ios-2", "", False),
                ("scw-m4-ios-1", "34359738368", False), ("drmeyers", "34359738368", False),
                ("scw32-mac-1", "34359738368", False), ("", "", False),
            ]:
                target = pathlib.Path(directory) / "job-env"
                target.unlink(missing_ok=True)
                result = subprocess.run(["/bin/bash", "-e", "-c", script], capture_output=True, text=True,
                                        env=dict(os.environ, PATH=directory + ":" + os.environ["PATH"], RAM=ram,
                                                 RUNNER_NAME=runner, GITHUB_ENV=str(target),
                                                 RUNNER_TEMP=directory, GITHUB_RUN_ID="123", GITHUB_RUN_ATTEMPT="2"), timeout=30)
                with self.subTest(runner=runner, ram=ram):
                    if runner in ("scw32-ios-1", "scw32-ios-2", "scw-m4-ios-1"):
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(target.read_text(), f"ZIRMETO_SIM_PREFIX=ts-ci-ios-{runner}\n"
                                         f"ZIRMETO_GATE_OWNER_FILE={directory}/zirmeto-simulator-123-2.pid\n"
                                         + ("ZIRMETO_GATE_PAIR=1\n" if paired else ""))
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertFalse(target.exists())

    def test_signing_job_only_accepts_main_manual_dispatch_in_the_canonical_repository(self):
        text = (WORKFLOWS / "daily-testflight.yml").read_text()
        self.assertRegex(text, r"(?m)^on:\n  workflow_dispatch:\n")
        guard = re.search(r"(?m)^    if: (.+)$", text).group(1).replace("&&", " and ")
        for event in ["workflow_dispatch", "push", "schedule", "pull_request", "pull_request_target", "workflow_run"]:
            for ref in ["refs/heads/main", "refs/heads/feature", "refs/pull/123/merge"]:
                for repository in ["codemyriad/zirmeto-ios", "fork/zirmeto-ios"]:
                    github = SimpleNamespace(event_name=event, ref=ref, repository=repository)
                    actual = eval(guard, {"__builtins__": {}}, {"github": github})
                    self.assertEqual(actual, event == "workflow_dispatch" and ref == "refs/heads/main"
                                     and repository == "codemyriad/zirmeto-ios")

    def test_selector_routes_only_allowlisted_trusted_events_to_self_hosted(self):
        for wf, job, value in job_runs_on_values():
            if wf != "ci.yml":
                continue  # Dedicated signing workflow is checked above.
            where = f"{wf}:{job}"
            for event_name, head_repo in (
                ("push", None),
                ("schedule", None),
                ("workflow_dispatch", None),
                ("pull_request", "codemyriad/zirmeto-ios"),
            ):
                for setting in (
                    None,
                    "",
                    " ",
                    "garbage{",
                    '["self-hosted","macOS","ARM64","cm-mac-m4"]',
                    "cm-mac-m4-typo",
                    "github",
                    "xcode-27",
                ):
                    variables = {} if setting is None else {"CM_MAC_RUNNER": setting}
                    with self.subTest(where=where, event=event_name, value=setting):
                        self.assertEqual(
                            select_runner(value, variables, event_name=event_name, head_repo=head_repo),
                            "xcode-27",
                        )
                for setting in ("cm-mac-m4", "CM-MAC-M4"):
                    with self.subTest(where=where, event=event_name, value=setting):
                        self.assertEqual(
                            select_runner(value, {"CM_MAC_RUNNER": setting}, event_name=event_name, head_repo=head_repo),
                            CM_MAC_M4,
                        )
            for untrusted_head in ("fork/zirmeto-ios", "codemyriad/other-repo", "", None):
                with self.subTest(where=where, untrusted_head=untrusted_head):
                    self.assertEqual(
                        select_runner(
                            value,
                            {"CM_MAC_RUNNER": "cm-mac-m4"},
                            event_name="pull_request",
                            head_repo=untrusted_head,
                        ),
                        "xcode-27",
                    )
            for prohibited_event in (
                "pull_request_target",
                "workflow_run",
                "issue_comment",
                "pull_request_review",
                "pull_request_review_comment",
                "discussion_comment",
                "release",
                "merge_group",
            ):
                with self.subTest(where=where, event=prohibited_event):
                    self.assertEqual(
                        select_runner(
                            value,
                            {"CM_MAC_RUNNER": "cm-mac-m4"},
                            event_name=prohibited_event,
                            head_repo="codemyriad/zirmeto-ios",
                        ),
                        "xcode-27",
                    )

    def test_perf_gate_schedule_and_labeled_isolation_contract(self):
        ci_text = (WORKFLOWS / "ci.yml").read_text(encoding="utf-8")
        self.assertIn("cron: '53 2 * * *'", ci_text)
        self.assertIn("types: [opened, synchronize, reopened, labeled]", ci_text)
        self.assertNotIn("label-gate", ci_text)
        self.assertFalse((ROOT / "scripts/ci-label-gate.py").exists())
        self.assertIn("scripts/test.sh app", ci_text)
        self.assertNotIn('"$HOME/bin/heavy-run"', ci_text)
        build_job = ci_text.split("\n  fast-and-build:\n", 1)[1]
        lock_minutes = int(re.search(r"ZIRMETO_LOCK_MINUTES: '([0-9]+)'", build_job).group(1))
        job_minutes = int(re.search(r"timeout-minutes: ([0-9]+)", build_job).group(1))
        gate_text = (WORKFLOWS / "simulator-gate.yml").read_text()
        gate_minutes = int(re.search(r"timeout-minutes: ([0-9]+)", gate_text).group(1))
        gate_lock_minutes = int(re.search(r"ZIRMETO_LOCK_MINUTES: '([0-9]+)'", gate_text).group(1))
        self.assertGreaterEqual(gate_minutes, gate_lock_minutes + 60,
                                "a queued gate needs its full run and cleanup after the lock wait")
        self.assertEqual(lock_minutes, 120, "CI must tolerate two queued simulator gates")
        self.assertEqual(job_minutes, 150)
        self.assertGreaterEqual(job_minutes - lock_minutes, 30,
                                "lock queuing must leave the existing build/performance work budget")
        self.assertIn('(ZIRMETO_PERF_GATE=1)" DerivedData.noindex/test-logs/hosted.log', ci_text)
        self.assertLess(
            ci_text.index("uses: actions/upload-artifact@v7"),
            ci_text.index("- name: Remove only this run's simulator clones"),
        )

        test_sh = (ROOT / "scripts/test.sh").read_text(encoding="utf-8")
        self.assertIn('export TEST_RUNNER_ZIRMETO_PERF_GATE="$ZIRMETO_PERF_GATE"', test_sh)
        self.assertIn("unset TEST_RUNNER_ZIRMETO_PERF_GATE", test_sh)

        group_expr = re.search(r"(?m)^  group: ci-\$\{\{ (.+) \}\}$", ci_text).group(1)
        cancel_expr = re.search(r"(?m)^  cancel-in-progress: \$\{\{ (.+) \}\}$", ci_text).group(1)
        perf_expr = re.search(r"(?m)^  ZIRMETO_PERF_GATE: \$\{\{ (.+) \}\}$", ci_text).group(1)

        def parse_jobs(text: str) -> dict[str, tuple[list[str], str]]:
            body = text.split("\njobs:\n", 1)[1]
            jobs: dict[str, tuple[list[str], str]] = {}
            for block in re.split(r"\n(?=  [A-Za-z0-9_-]+:\n)", "\n" + body):
                job_match = re.match(r"\s*([A-Za-z0-9_-]+):\n", block)
                if not job_match:
                    continue
                needs: list[str] = []
                if needs_match := re.search(r"(?m)^    needs:\s*(.+)$", block):
                    raw = needs_match.group(1).strip()
                    if raw.startswith("[") and raw.endswith("]"):
                        needs = [item.strip() for item in raw[1:-1].split(",") if item.strip()]
                    else:
                        needs = [raw]
                cond = "success()"
                if if_match := re.search(r"(?m)^    if:\s*(.+)$", block):
                    raw_if = if_match.group(1).strip().removeprefix("${{").removesuffix("}}").strip()
                    has_status_fn = bool(re.search(r"\b(?:always|cancelled|failure|success)\s*\(", raw_if))
                    cond = raw_if if has_status_fn else f"success() && ({raw_if})"
                jobs[job_match.group(1)] = (needs, cond)
            return jobs

        def simulate_dag(jobs: dict[str, tuple[list[str], str]], **ctx) -> set[str]:
            results: dict[str, str] = {}
            for job_id, (needs, cond) in jobs.items():
                need_map = {n: results[n] for n in needs}
                active = bool(eval_gha_expr(cond, needs_results=need_map, **ctx))
                results[job_id] = "success" if active else "skipped"
            return {job_id for job_id, res in results.items() if res == "success"}

        ci_jobs = parse_jobs(ci_text)
        self.assertEqual(set(ci_jobs), {"harness", "fast-and-build"})

        # Regression: prove the simulator catches skipped-ancestor bugs (Android #192 class).
        broken_dag = {
            "gate": ([], "success() && (github.event_name == 'pull_request' && github.event.action == 'labeled')"),
            "downstream": (["gate"], "success() && (github.event_name == 'push' || github.event_name == 'pull_request')"),
        }
        self.assertEqual(simulate_dag(broken_dag, event_name="push"), set())

        # 1. Unlabeled PR (opened / synchronize / reopened)
        for action in ("opened", "synchronize", "reopened"):
            self.assertEqual(
                simulate_dag(ci_jobs, event_name="pull_request", action=action),
                {"harness", "fast-and-build"},
            )
            self.assertEqual("ci-" + eval_gha_expr(group_expr, event_name="pull_request", action=action), "ci-pr-123")
            self.assertTrue(bool(eval_gha_expr(cancel_expr, event_name="pull_request", action=action)))
            self.assertEqual(eval_gha_expr(perf_expr, event_name="pull_request", action=action), "")

        # 2. Labeled PR with full-ci: isolated non-cancelling group, full DAG runs, ZIRMETO_PERF_GATE == '1'
        self.assertEqual(
            simulate_dag(
                ci_jobs,
                event_name="pull_request",
                action="labeled",
                added_label="full-ci",
                labels=("full-ci",),
            ),
            {"harness", "fast-and-build"},
        )
        self.assertEqual(
            "ci-" + eval_gha_expr(group_expr, event_name="pull_request", action="labeled", added_label="full-ci", run_id=777),
            "ci-pr-123-label-777",
        )
        self.assertFalse(bool(eval_gha_expr(cancel_expr, event_name="pull_request", action="labeled", added_label="full-ci")))
        self.assertEqual(
            eval_gha_expr(perf_expr, event_name="pull_request", action="labeled", added_label="full-ci", labels=("full-ci",)),
            "1",
        )

        # Opened-with-label also runs CI; its existing distinct group avoids cancellation.
        self.assertEqual(simulate_dag(ci_jobs, event_name="pull_request", action="opened",
                                     labels=("full-ci",)), {"harness", "fast-and-build"})
        self.assertEqual("ci-" + eval_gha_expr(group_expr, event_name="pull_request", action="opened",
                                        labels=("full-ci",)), "ci-pr-123")
        self.assertEqual(eval_gha_expr(perf_expr, event_name="pull_request", action="opened",
                                 labels=("full-ci",)), "1")

        # 3. Labeled PR with unrelated label: isolated non-cancelling group, zero jobs run
        self.assertEqual(
            simulate_dag(
                ci_jobs,
                event_name="pull_request",
                action="labeled",
                added_label="docs",
                labels=("docs",),
            ),
            set(),
        )
        self.assertFalse(bool(eval_gha_expr(cancel_expr, event_name="pull_request", action="labeled", added_label="docs")))

        # 4. Push to main, nightly schedule, and workflow_dispatch: full DAG runs, never cancelled
        for event_name, expected_perf in (("push", ""), ("schedule", "1"), ("workflow_dispatch", "1")):
            self.assertEqual(simulate_dag(ci_jobs, event_name=event_name), {"harness", "fast-and-build"})
            self.assertEqual("ci-" + eval_gha_expr(group_expr, event_name=event_name, run_id=555), "ci-run-555")
            self.assertFalse(bool(eval_gha_expr(cancel_expr, event_name=event_name)))
            self.assertEqual(eval_gha_expr(perf_expr, event_name=event_name), expected_perf)

    def test_workflows_do_not_use_node20_deprecated_actions(self):
        min_major = {
            "actions/checkout": 5,
            "actions/upload-artifact": 6,
            "actions/download-artifact": 7,
            "actions/cache": 5,
            "actions/cache/restore": 5,
            "actions/cache/save": 5,
        }
        files = sorted(WORKFLOWS.glob("*.yml")) + sorted((ROOT / ".github/actions").glob("**/action.yml"))
        self.assertTrue(files)
        for path in files:
            text = path.read_text(encoding="utf-8")
            for match in re.finditer(r"uses:\s*([A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+)@([^\s#]+)", text):
                action, ref = match.group(1), match.group(2)
                if action not in min_major:
                    continue
                if re.fullmatch(r"[0-9a-f]{40}", ref):
                    continue
                ver_match = re.match(r"v(\d+)(?:\.|$)", ref)
                self.assertIsNotNone(ver_match, f"{path.name}: unexpected ref {action}@{ref}")
                self.assertGreaterEqual(
                    int(ver_match.group(1)),
                    min_major[action],
                    f"{path.name}: {action}@{ref} uses Node 20; upgrade to >= v{min_major[action]}",
                )


if __name__ == "__main__":
    unittest.main()
