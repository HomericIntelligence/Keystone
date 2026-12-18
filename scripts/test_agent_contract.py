#!/usr/bin/env python3
"""Contract test for the root agent documents and Athena consumer wiring (#668).

Structural checks run anywhere (stdlib only). Byte-equality against the
canonical Athena catalog is enforced in CI by the reusable
agent-contract workflow job; when ATHENA_CONTRACT_CATALOG_ROOT points at an
Athena checkout, this test additionally imports Athena's own parser (no
duplicated catalog logic) and byte-compares the generated block, which also
enables the renamed/reworded negative fixtures.

Run: uv run --locked python scripts/test_agent_contract.py
"""

from __future__ import annotations

import os
import re
import shutil
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
START = "<!-- BEGIN ATHENA DEVELOPMENT PRINCIPLES: agent-contract-v1.0.0 -->"
END = "<!-- END ATHENA DEVELOPMENT PRINCIPLES -->"
PROVIDER = "HomericIntelligence/Athena/.github/workflows/_agent-contract.yml@agent-contract-v1.0.0"
MAX_BYTES = 256 * 1024
ROW = re.compile(
    r"\A- \[(?P<pid>P[0-9]{3}) — (?P<name>[^\]]+)\]"
    r"\((?P<url>https://github\.com/HomericIntelligence/Athena/blob/"
    r"agent-contract-v1\.0\.0/docs/principles/details/(?P<detail>p[0-9]{3}-[a-z0-9-]+\.md))\)"
    r" — (?P<desc>.+)\Z"
)
EXPECTED_IDS = tuple(f"P{i:03d}" for i in range(1, 92))
CATALOG_ROOT = os.environ.get("ATHENA_CONTRACT_CATALOG_ROOT")


def read_regular(path: Path) -> bytes | None:
    if path.is_symlink() or not path.is_file():
        return None
    return path.read_bytes()


def check_contract(root: Path) -> list[str]:
    """Validate AGENTS.md/CLAUDE.md under root; return failure strings."""
    errors: list[str] = []
    agents_raw = read_regular(root / "AGENTS.md")
    if agents_raw is None:
        return ["AGENTS.md missing, symlinked, or not regular"]
    if len(agents_raw) > MAX_BYTES:
        errors.append("AGENTS.md exceeds 256KiB")
    try:
        agents = agents_raw.decode("utf-8")
    except UnicodeDecodeError:
        return errors + ["AGENTS.md is not UTF-8"]

    claude_raw = read_regular(root / "CLAUDE.md")
    if claude_raw is None:
        errors.append("CLAUDE.md missing, symlinked, or not regular")
    elif claude_raw != b"@AGENTS.md\n":
        errors.append("CLAUDE.md bytes must equal '@AGENTS.md\\n'")

    lines = agents.split("\n")
    starts = [i for i, line in enumerate(lines) if line == START]
    ends = [i for i, line in enumerate(lines) if line == END]
    if len(starts) != 1 or len(ends) != 1 or starts[0] >= ends[0]:
        return errors + ["AGENTS.md must contain exactly one principles block"]
    rows = lines[starts[0] + 1 : ends[0]]
    if len(rows) != 91:
        errors.append(f"principles block must have 91 rows, found {len(rows)}")
    ids: list[str] = []
    for row in rows:
        match = ROW.fullmatch(row)
        if match is None:
            errors.append(f"malformed principles row: {row[:80]!r}")
            continue
        ids.append(match.group("pid"))
        if not match.group("detail").startswith(f"{match.group('pid').lower()}-"):
            errors.append(f"detail link mismatch for {match.group('pid')}")
    if tuple(ids) != EXPECTED_IDS:
        errors.append("principle ids must be P001-P091 unique and ordered")
    return errors


def catalog_block() -> str | None:
    if not CATALOG_ROOT:
        return None
    import importlib.util

    module_path = Path(CATALOG_ROOT) / "scripts" / "policies" / "agent_contract.py"
    spec = importlib.util.spec_from_file_location("athena_contract", module_path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    principles, errors = module.parse_principles_catalog(Path(CATALOG_ROOT))
    assert not errors, errors
    return module.render_principles_block(principles)


def needs_closure(jobs: dict, start: str) -> set[str]:
    seen: set[str] = set()
    first = jobs.get(start, {}).get("needs") or []
    stack = [first] if isinstance(first, str) else list(first)
    while stack:
        job = stack.pop()
        if job in seen:
            continue
        seen.add(job)
        nxt = jobs.get(job, {}).get("needs") or []
        stack.extend([nxt] if isinstance(nxt, str) else nxt)
    return seen


class RealRootTest(unittest.TestCase):
    def test_documents_satisfy_contract(self) -> None:
        self.assertEqual(check_contract(ROOT), [])

    def test_block_matches_athena_catalog_when_available(self) -> None:
        block = catalog_block()
        if block is None:
            self.skipTest("ATHENA_CONTRACT_CATALOG_ROOT not set")
        agents = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
        self.assertIn(block, agents)

    def test_direct_caller_workflows_consume_immutable_provider(self) -> None:
        import yaml

        for name in (
            "_required",
            "extras",
            "profiling-weekly",
            "release-please",
            "linux-x86-release",
        ):
            doc = yaml.safe_load(
                (ROOT / ".github" / "workflows" / f"{name}.yml").read_text()
            )
            job = doc["jobs"]["agent-contract"]
            self.assertEqual(job["uses"], PROVIDER, name)
            self.assertEqual(job.get("permissions"), {"contents": "read"}, name)
        required = yaml.safe_load(
            (ROOT / ".github" / "workflows" / "_required.yml").read_text()
        )
        gate_needs = required["jobs"]["required-checks-gate"]["needs"]
        self.assertIn("agent-contract", gate_needs)
        profiling = yaml.safe_load(
            (ROOT / ".github" / "workflows" / "profiling-weekly.yml").read_text()
        )
        self.assertIn(
            "agent-contract",
            needs_closure(profiling["jobs"], "profiling-summary"),
        )
        release = yaml.safe_load(
            (ROOT / ".github" / "workflows" / "release-please.yml").read_text()
        )
        self.assertIn("agent-contract", needs_closure(release["jobs"], "publish-linux-x86"))


class FixtureMutationTest(unittest.TestCase):
    """Each mutation of a valid copy must be rejected by check_contract."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.agents = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
        self.claude = (ROOT / "CLAUDE.md").read_bytes()
        (self.tmp / "AGENTS.md").write_text(self.agents)
        (self.tmp / "CLAUDE.md").write_bytes(self.claude)

    def mutate_agents(self, text: str) -> list[str]:
        (self.tmp / "AGENTS.md").write_text(text)
        return check_contract(self.tmp)

    def rows(self) -> tuple[list[str], list[str]]:
        lines = self.agents.split("\n")
        start = lines.index(START)
        end = lines.index(END)
        return lines, lines[start + 1 : end]

    def render(self, lines: list[str], rows: list[str]) -> list[str]:
        lines[lines.index(START) + 1 : lines.index(END)] = rows
        return self.mutate_agents("\n".join(lines))

    def test_missing_block_rejected(self) -> None:
        self.assertTrue(self.mutate_agents(self.agents.replace(START, "<!--x-->")))

    def test_duplicate_block_rejected(self) -> None:
        self.assertTrue(self.mutate_agents(self.agents.replace(START, START + "\n" + START)))

    def test_reordered_rows_rejected(self) -> None:
        lines, rows = self.rows()
        rows[0], rows[1] = rows[1], rows[0]
        self.assertTrue(self.render(lines, rows))

    def test_extra_row_rejected(self) -> None:
        lines, rows = self.rows()
        rows.append(rows[-1])
        self.assertTrue(self.render(lines, rows))

    def test_missing_row_rejected(self) -> None:
        lines, rows = self.rows()
        del rows[40]
        self.assertTrue(self.render(lines, rows))

    def test_relinked_row_rejected(self) -> None:
        lines, rows = self.rows()
        rows[0] = rows[0].replace("agent-contract-v1.0.0", "main")
        self.assertTrue(self.render(lines, rows))

    def test_malformed_row_rejected(self) -> None:
        lines, rows = self.rows()
        rows[0] = rows[0].replace("](", "] (")
        self.assertTrue(self.render(lines, rows))

    def test_oversized_agents_rejected(self) -> None:
        self.assertTrue(self.mutate_agents(self.agents + "x" * MAX_BYTES))

    def test_symlinked_agents_rejected(self) -> None:
        target = self.tmp / "target.md"
        target.write_text(self.agents)
        (self.tmp / "AGENTS.md").unlink()
        (self.tmp / "AGENTS.md").symlink_to(target)
        self.assertTrue(check_contract(self.tmp))

    def test_claude_bytes_rejected(self) -> None:
        (self.tmp / "CLAUDE.md").write_bytes(b"Follow AGENTS.md.\n")
        self.assertTrue(check_contract(self.tmp))

    @unittest.skipUnless(CATALOG_ROOT, "requires Athena catalog checkout")
    def test_renamed_or_reworded_row_rejected(self) -> None:
        # Rename detection is the catalog byte-compare (enforced in CI by the
        # reusable agent-contract job); structurally the row still parses.
        block = catalog_block()
        assert block is not None
        tampered = block.replace("Keep It Simple", "Keep It Fancy", 1)
        mutated = self.agents.replace(block, tampered)
        (self.tmp / "AGENTS.md").write_text(mutated)
        self.assertEqual(check_contract(self.tmp), [])
        self.assertNotIn(block, mutated)


if __name__ == "__main__":
    unittest.main()
