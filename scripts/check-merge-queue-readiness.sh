#!/usr/bin/env bash

set -euo pipefail

# PyYAML is already present in Keystone's locked development environment via
# Conan and pre-commit.  Use the lock so this check behaves the same locally
# and in the CI image.
exec uv run --frozen python - <<'PYEOF'
from __future__ import annotations

import copy
import re
import sys
from pathlib import Path
from typing import Any

import yaml


class WorkflowLoader(yaml.SafeLoader):
    """YAML 1.2-style booleans for GitHub workflow keys such as `on`."""


WorkflowLoader.yaml_implicit_resolvers = copy.deepcopy(
    yaml.SafeLoader.yaml_implicit_resolvers
)
for first_character, resolvers in WorkflowLoader.yaml_implicit_resolvers.items():
    WorkflowLoader.yaml_implicit_resolvers[first_character] = [
        resolver for resolver in resolvers if resolver[0] != "tag:yaml.org,2002:bool"
    ]
WorkflowLoader.add_implicit_resolver(
    "tag:yaml.org,2002:bool",
    re.compile(r"^(?:true|false)$", re.IGNORECASE),
    list("tTfF"),
)


PRODUCERS = (
    Path(".github/workflows/_required.yml"),
    Path(".github/workflows/extras.yml"),
)
PUBLISHER = Path(".github/workflows/release-please.yml")
WORKFLOW_PATTERNS = ("*.yml", "*.yaml")
SMOKE_FILENAMES = frozenset({"merge-queue-smoke.yml", "merge-queue-smoke.yaml"})

# Each exception must bind the workflow path, job id, step name, and exact
# condition. There are currently no intentional event guards in a required
# validator; publication-only exceptions can be added here when evidence calls
# for one without weakening the scan or validation step that precedes it.
ALLOWED_REQUIRED_STEP_EVENT_GUARDS: frozenset[tuple[str, str, str, str]] = frozenset()

# Define the live required-context contract once.  Producer ownership is
# derived from each workflow's job names below, including the duplicate
# `coverage` producer that currently exists in both real workflows.
REQUIRED_CONTEXTS = frozenset(
    {
        "build",
        "coverage",
        "deps/version-sync",
        "install",
        "integration-tests",
        "lint",
        "package",
        "release",
        "schema-validation",
        "security/dependency-scan",
        "security/secrets-scan",
        "test",
        "unit-tests",
    }
)

failures: list[str] = []
observed_step_guard_allowlist: set[tuple[str, str, str, str]] = set()


def fail(message: str) -> None:
    failures.append(message)
    print(f"ERROR: {message}", file=sys.stderr)


def load_workflow(path: Path) -> dict[str, Any]:
    try:
        document = yaml.load(path.read_text(encoding="utf-8"), Loader=WorkflowLoader)
    except (OSError, UnicodeError, yaml.YAMLError) as error:
        fail(f"{path}: cannot parse workflow YAML: {error}")
        return {}

    if not isinstance(document, dict):
        fail(f"{path}: workflow root must be a mapping")
        return {}
    if "on" not in document:
        fail(f"{path}: parser did not preserve the literal `on` key")
    return document


def discover_workflow_files(directory: Path) -> list[Path]:
    paths = {
        path
        for pattern in WORKFLOW_PATTERNS
        for path in directory.glob(pattern)
        if path.is_file()
    }
    return sorted(paths)


def smoke_carrier_violations(paths: list[Path]) -> list[str]:
    violations: list[str] = []
    for path in paths:
        if path.name in SMOKE_FILENAMES:
            violations.append(f"{path}: smoke-only merge-group carrier remains")

        workflow = load_workflow(path)
        jobs = workflow.get("jobs")
        if not isinstance(jobs, dict):
            continue
        for job_id, job in jobs.items():
            name = job.get("name") if isinstance(job, dict) else None
            if job_id == "merge-queue-smoke" or name == "merge-queue-smoke":
                violations.append(f"{path}: smoke-only merge-queue job remains")
    return violations


def require_event_parity(path: Path, workflow: dict[str, Any]) -> None:
    events = workflow.get("on")
    if not isinstance(events, dict):
        fail(f"{path}: `on` must be an event mapping")
        return

    push = events.get("push")
    if not isinstance(push, dict) or push.get("branches") != [
        "main",
        "develop",
        "claude/**",
    ]:
        fail(f"{path}: existing push branches changed or are missing")

    pull_request = events.get("pull_request")
    if not isinstance(pull_request, dict) or pull_request.get("branches") != [
        "main",
        "develop",
    ]:
        fail(f"{path}: existing pull_request branches changed or are missing")

    merge_group = events.get("merge_group")
    if not isinstance(merge_group, dict):
        fail(f"{path}: missing merge_group event mapping")
    elif merge_group.get("types") != ["checks_requested"]:
        fail(f"{path}: merge_group must be limited to checks_requested")
    elif set(merge_group) != {"types"}:
        fail(f"{path}: unsupported merge_group configuration")


def require_event_sha_concurrency(path: Path, workflow: dict[str, Any]) -> None:
    concurrency = workflow.get("concurrency")
    if not isinstance(concurrency, dict):
        fail(f"{path}: concurrency must be a mapping")
        return

    group = concurrency.get("group")
    if not isinstance(group, str):
        fail(f"{path}: concurrency.group must be a string")
        return
    for expression in ("${{ github.event_name }}", "${{ github.sha }}"):
        if expression not in group:
            fail(f"{path}: concurrency.group must include {expression}")

    if concurrency.get("cancel-in-progress") is not True:
        fail(f"{path}: cancel-in-progress must remain true")


def job_names(path: Path, workflow: dict[str, Any]) -> dict[str, str]:
    jobs = workflow.get("jobs")
    if not isinstance(jobs, dict):
        fail(f"{path}: jobs must be a mapping")
        return {}

    names: dict[str, str] = {}
    for job_id, job in jobs.items():
        if not isinstance(job_id, str) or not isinstance(job, dict):
            fail(f"{path}: malformed job entry {job_id!r}")
            continue
        name = job.get("name")
        if not isinstance(name, str):
            fail(f"{path}: job {job_id} must have a stable name")
            continue
        names[job_id] = name

        condition = job.get("if")
        if isinstance(condition, str) and (
            "github.event" in condition
            or "merge_group" in condition
            or "pull_request" in condition
        ):
            fail(
                f"{path}: job {job_id} has an event condition that breaks "
                "pull-request/merge-group parity"
            )
    return names


def required_step_event_guard_violations(
    path: Path,
    workflow: dict[str, Any],
    names: dict[str, str],
) -> list[str]:
    jobs = workflow.get("jobs", {})
    violations: list[str] = []
    for job_id, name in names.items():
        if name not in REQUIRED_CONTEXTS:
            continue
        job = jobs[job_id]
        steps = job.get("steps")
        if not isinstance(steps, list):
            continue
        for index, step in enumerate(steps):
            if not isinstance(step, dict):
                continue
            condition = step.get("if")
            if not isinstance(condition, str) or not (
                "github.event" in condition
                or "merge_group" in condition
                or "pull_request" in condition
            ):
                continue
            step_name = step.get("name")
            if not isinstance(step_name, str):
                step_name = f"step[{index}]"
            key = (path.as_posix(), job_id, step_name, condition.strip())
            if key in ALLOWED_REQUIRED_STEP_EVENT_GUARDS:
                observed_step_guard_allowlist.add(key)
                continue
            violations.append(
                f"{path}: required context {name} ({job_id}) step "
                f"{step_name!r} has an unapproved event guard: {condition}"
            )
    return violations


def require_context_reachability(
    path: Path,
    workflow: dict[str, Any],
    names: dict[str, str],
) -> set[str]:
    owned_contexts = REQUIRED_CONTEXTS.intersection(names.values())
    if not owned_contexts:
        fail(f"{path}: producer emits no live required context")
        return set()

    jobs = workflow.get("jobs", {})
    checked_jobs: set[str] = set()
    visiting_jobs: set[str] = set()

    def check_queue_job(job_id: str) -> None:
        if job_id in visiting_jobs:
            fail(f"{path}: queue dependency cycle: {job_id}")
            return
        if job_id in checked_jobs:
            return
        job = jobs.get(job_id)
        if not isinstance(job, dict):
            fail(f"{path}: queue dependency is missing: {job_id}")
            return
        checked_jobs.add(job_id)
        visiting_jobs.add(job_id)
        if "if" in job and names.get(job_id) not in REQUIRED_CONTEXTS:
            fail(f"{path}: queue dependency {job_id} must be unconditional")
        if "continue-on-error" in job:
            fail(f"{path}: queue job {job_id} must not ignore failure")

        steps = job.get("steps")
        if not isinstance(steps, list) or not any(
            isinstance(step, dict)
            and isinstance(step.get("run"), str)
            and step["run"].strip()
            and "if" not in step
            and "continue-on-error" not in step
            for step in steps
        ):
            fail(f"{path}: queue job has no unconditional command: {job_id}")

        dependencies = job.get("needs", [])
        if isinstance(dependencies, str):
            dependencies = [dependencies]
        if not isinstance(dependencies, list) or any(
            not isinstance(dependency, str)
            or re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]*", dependency) is None
            for dependency in dependencies
        ):
            fail(f"{path}: unsupported queue dependencies: {job_id}")
        else:
            for dependency in dependencies:
                check_queue_job(dependency)
        visiting_jobs.remove(job_id)

    for context in sorted(owned_contexts):
        matching_jobs = [job_id for job_id, name in names.items() if name == context]
        # Coverage intentionally has a real producer in each workflow. Each
        # workflow must still have one unambiguous job for a required context.
        if len(matching_jobs) != 1:
            fail(
                f"{path}: required context {context} needs exactly one producer "
                "per workflow"
            )
        for job_id in matching_jobs:
            job = jobs[job_id]
            if "if" in job:
                fail(
                    f"{path}: required context {context} ({job_id}) must be "
                    "unconditional for pull_request and merge_group"
                )
            check_queue_job(job_id)
    for violation in required_step_event_guard_violations(path, workflow, names):
        fail(violation)
    return set(owned_contexts)


def require_required_checks_gate(
    path: Path, workflow: dict[str, Any], names: dict[str, str]
) -> None:
    """Fail closed unless _required.yml carries the aggregate gate (#667)."""
    jobs = workflow.get("jobs", {})
    by_id = jobs.get("required-checks-gate")
    by_name = [job_id for job_id, name in names.items() if name == "required-checks-gate"]
    if not isinstance(by_id, dict) or by_name != ["required-checks-gate"]:
        fail(f"{path}: exactly one required-checks-gate job (id and name) is required")
        return
    gate = by_id

    if gate.get("if") != "${{ always() }}":
        fail(f"{path}: required-checks-gate must run with if: ${{{{ always() }}}}")

    expected_needs = {
        job_id for job_id, name in names.items() if name in REQUIRED_CONTEXTS
    }
    # #668: the Athena agent-contract consumer is a mandatory gate need even
    # though it is not yet a live ruleset context (that cutover is #671).
    if names.get("agent-contract") != "agent-contract":
        fail(f"{path}: agent-contract consumer job is required by the gate")
    expected_needs.add("agent-contract")
    needs = gate.get("needs")
    if isinstance(needs, str):
        needs = [needs]
    if not isinstance(needs, list) or any(not isinstance(n, str) for n in needs):
        fail(f"{path}: required-checks-gate needs must be a list of job ids")
        return
    if set(needs) != expected_needs or len(needs) != len(set(needs)):
        fail(
            f"{path}: required-checks-gate needs must equal every gating job "
            f"(missing={sorted(expected_needs - set(needs))}, "
            f"extra={sorted(set(needs) - expected_needs)})"
        )

    if gate.get("permissions") != {"contents": "read"}:
        fail(f"{path}: required-checks-gate must hold read-only permissions")
    timeout = gate.get("timeout-minutes")
    if not isinstance(timeout, int) or isinstance(timeout, bool) or not 1 <= timeout <= 30:
        fail(f"{path}: required-checks-gate timeout-minutes must be bounded (1-30)")
    if not gate.get("runs-on"):
        fail(f"{path}: required-checks-gate must declare runs-on")

    if "secrets." in str(gate):
        fail(f"{path}: required-checks-gate must not reference secrets")
    steps = gate.get("steps")
    if not isinstance(steps, list) or len(steps) != 1 or not isinstance(steps[0], dict):
        fail(f"{path}: required-checks-gate must have exactly one verification step")
        return
    step = steps[0]
    if "uses" in step:
        fail(f"{path}: required-checks-gate step must not use actions (no checkout/cache/install)")
        return
    env = step.get("env")
    if not isinstance(env, dict) or "toJson(needs)" not in str(env.get("NEEDS_JSON", "")):
        fail(f"{path}: required-checks-gate step must pass toJson(needs) via NEEDS_JSON")
    script = step.get("run")
    if not isinstance(script, str) or "result" not in script or "success" not in script:
        fail(f"{path}: required-checks-gate step must require every result to be success")
    elif "sys.exit(1)" not in script:
        fail(f"{path}: required-checks-gate step must exit 1 on a non-success result")


def _conan_cache_key(job: dict[str, Any]) -> str | None:
    for step in job.get("steps") or []:
        if not isinstance(step, dict):
            continue
        uses = step.get("uses") or ""
        with_block = step.get("with") or {}
        if "actions/cache" in str(uses) and ".conan2" in str(with_block.get("path", "")):
            return str(with_block.get("key", ""))
    return None


def require_cold_cache_budget(path: Path, jobs: dict[str, Any], job_ids: tuple[str, ...]) -> None:
    """Bounded cold-cache budget for the build/coverage contexts (#669).

    Measured warm-cache phases on current main: ~13m total for coverage
    (install-deps ~7m, conan install ~3m, build+tests ~2m). Cold cache adds
    the dev-image build, full conan dependency builds, and FetchContent
    downloads; the historical 30m bound cancelled mid-bootstrap. Jobs must
    carry evidence-based headroom (45m) under a hard 60m cap, share one
    deterministic conan cache keyed on every dependency input, and restore
    sccache so repeated compiles stay cheap.
    """
    keys: set[str] = set()
    for job_id in job_ids:
        job = jobs.get(job_id)
        if not isinstance(job, dict):
            fail(f"{path}: cold-cache job {job_id} is missing")
            continue
        timeout = job.get("timeout-minutes")
        if not isinstance(timeout, int) or isinstance(timeout, bool) or not 45 <= timeout <= 60:
            fail(
                f"{path}: {job_id} cold-cache timeout must be within [45, 60] "
                f"minutes (measured budget), found {timeout!r}"
            )
        key = _conan_cache_key(job)
        if key is None:
            fail(f"{path}: {job_id} must restore the shared conan cache")
        else:
            keys.add(key)
            if "hashFiles('conanfile.py'" not in key or "conan.lock" not in key:
                fail(
                    f"{path}: {job_id} conan cache key must include every "
                    "dependency input (conanfile.py and conan.lock)"
                )
        if not any(
            "sccache-action" in str(step.get("uses", ""))
            for step in job.get("steps") or []
            if isinstance(step, dict)
        ):
            fail(f"{path}: {job_id} must restore sccache")
    if len(keys) > 1:
        fail(f"{path}: build/coverage jobs must share one conan cache key")


AGENT_CONTRACT_PROVIDER = (
    "HomericIntelligence/Athena/.github/workflows/"
    "_agent-contract.yml@agent-contract-v1.0.0"
)
# Direct-caller inventory (#668 amendment): every protected-event or
# publish/release workflow in .github/workflows must call the immutable
# Athena provider. Terminal jobs must depend on it transitively.
DIRECT_CALLERS = {
    "_required.yml": "required-checks-gate",
    "extras.yml": None,
    "profiling-weekly.yml": "profiling-summary",
    "release-please.yml": "publish-linux-x86",
    "linux-x86-release.yml": "release-linux-x86",
    "codeql.yml": None,
}


def _needs_closure(jobs: dict[str, Any], start: str) -> set[str]:
    seen: set[str] = set()
    stack = jobs.get(start, {}).get("needs") or []
    if isinstance(stack, str):
        stack = [stack]
    while stack:
        job = stack.pop()
        if job in seen or job not in jobs:
            continue
        seen.add(job)
        nxt = jobs[job].get("needs") or []
        stack.extend([nxt] if isinstance(nxt, str) else nxt)
    return seen


def require_direct_caller_inventory() -> None:
    directory = Path(".github/workflows")
    discovered = {path.name for path in discover_workflow_files(directory)}
    for name in sorted(discovered - set(DIRECT_CALLERS)):
        fail(f".github/workflows/{name}: workflow not in agent-contract inventory")
    for name, terminal_job in sorted(DIRECT_CALLERS.items()):
        path = directory / name
        if name not in discovered:
            fail(f"{path}: inventoried direct caller is missing")
            continue
        workflow = load_workflow(path)
        jobs = workflow.get("jobs")
        if not isinstance(jobs, dict):
            fail(f"{path}: jobs must be a mapping")
            continue
        job = jobs.get("agent-contract")
        if not isinstance(job, dict):
            fail(f"{path}: missing agent-contract direct-caller job")
            continue
        if job.get("uses") != AGENT_CONTRACT_PROVIDER:
            fail(f"{path}: agent-contract job must use the immutable provider ref")
        if job.get("permissions") != {"contents": "read"}:
            fail(f"{path}: agent-contract job must hold read-only permissions")
        if "secrets" in job:
            fail(f"{path}: agent-contract job must not pass secrets")
        if terminal_job is not None and terminal_job != "required-checks-gate":
            if "agent-contract" not in _needs_closure(jobs, terminal_job):
                fail(
                    f"{path}: terminal job {terminal_job} must depend on "
                    "agent-contract transitively"
                )


require_direct_caller_inventory()


for violation in smoke_carrier_violations(
    discover_workflow_files(Path(".github/workflows"))
):
    fail(violation)

emitted_required_contexts: set[str] = set()
for producer in PRODUCERS:
    workflow = load_workflow(producer)
    require_event_parity(producer, workflow)
    require_event_sha_concurrency(producer, workflow)
    names = job_names(producer, workflow)
    emitted_required_contexts.update(
        require_context_reachability(producer, workflow, names)
    )
    if producer == PRODUCERS[0]:
        require_required_checks_gate(producer, workflow, names)
        require_cold_cache_budget(producer, workflow.get("jobs") or {}, ("build", "coverage"))
    else:
        require_cold_cache_budget(producer, workflow.get("jobs") or {}, ("coverage",))

missing_contexts = REQUIRED_CONTEXTS.difference(emitted_required_contexts)
if missing_contexts:
    fail(
        "live required contexts missing from real producers: "
        + ", ".join(sorted(missing_contexts))
    )

unused_step_guard_allowlist = (
    ALLOWED_REQUIRED_STEP_EVENT_GUARDS - observed_step_guard_allowlist
)
if unused_step_guard_allowlist:
    fail(
        "unused required-step event-guard allowlist entries: "
        + repr(sorted(unused_step_guard_allowlist))
    )

schema_runner = Path("scripts/run_ci_local.sh").read_text(encoding="utf-8")
function_start = schema_runner.find("run_schema-validation() {")
function_end = schema_runner.find("\n}", function_start)
if function_start < 0 or function_end < 0:
    fail("scripts/run_ci_local.sh: missing run_schema-validation function")
else:
    schema_body = schema_runner[function_start:function_end]
    for command in (
        "./scripts/check-workflow-schema.sh",
        "./scripts/test-workflow-schema-validation.sh",
        "./scripts/check-merge-queue-readiness.sh",
    ):
        if command not in schema_body:
            fail(f"scripts/run_ci_local.sh: schema-validation must execute {command}")
    if "|| true" in schema_body:
        fail("scripts/run_ci_local.sh: schema-validation must fail closed")

step_guard_fixture_path = Path(
    "tests/fixtures/merge-queue-readiness/step-event-guard.yml"
)
step_guard_fixture = load_workflow(step_guard_fixture_path)
fixture_names = job_names(step_guard_fixture_path, step_guard_fixture)
fixture_guard_violations = required_step_event_guard_violations(
    step_guard_fixture_path,
    step_guard_fixture,
    fixture_names,
)
if not fixture_guard_violations:
    fail("step-level event-guard negative fixture was not rejected")

alternate_fixture_dir = Path("tests/fixtures/merge-queue-readiness")
alternate_fixture_violations = smoke_carrier_violations(
    discover_workflow_files(alternate_fixture_dir)
)
if not any(
    "merge-queue-smoke.yaml" in violation for violation in alternate_fixture_violations
):
    fail("alternate-extension smoke-carrier negative fixture was not discovered")

publisher = load_workflow(PUBLISHER)
publisher_events = publisher.get("on")
if isinstance(publisher_events, dict) and "merge_group" in publisher_events:
    fail(f"{PUBLISHER}: artifact publisher must not run on merge_group")

if failures:
    print(
        f"Merge-queue readiness validation failed with {len(failures)} error(s).",
        file=sys.stderr,
    )
    raise SystemExit(1)

print("Merge-queue readiness validation passed.")
PYEOF
