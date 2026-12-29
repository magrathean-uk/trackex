"""Tests for scripts/swift-scan-needed.sh and its use in .github/workflows/codeql.yml."""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "swift-scan-needed.sh"
WORKFLOW = (ROOT / ".github" / "workflows" / "codeql.yml").read_text()


class SwiftScanNeededTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.repo = Path(work.name, "repo")
        self.repo.mkdir()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                        GIT_AUTHOR_NAME="Test", GIT_AUTHOR_EMAIL="test@example.invalid",
                        GIT_COMMITTER_NAME="Test", GIT_COMMITTER_EMAIL="test@example.invalid")
        self.git("init", "-q", "-b", "main")

    def git(self, *arguments):
        subprocess.run(["git", *arguments], cwd=self.repo, env=self.env, check=True, capture_output=True)

    def write(self, *paths):
        for path in paths:
            file = self.repo / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(f"synthetic content of {path}\n")

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "synthetic")

    def pull_request(self, change, base=("README.md",)):
        """Leaves HEAD on a merge of one change into main, as GitHub checks out a pull request."""
        self.write(*base)
        self.commit()
        self.git("checkout", "-q", "-b", "change")
        change()
        self.commit()
        self.git("checkout", "-q", "main")
        self.git("merge", "-q", "--no-ff", "-m", "synthetic merge", "change")

    def answer(self, event="pull_request", cwd=None):
        result = subprocess.run(["bash", str(SCRIPT), event], cwd=cwd or self.repo, env=self.env,
                                capture_output=True, text=True, check=True)
        return result.stdout

    def answer_for(self, *paths):
        self.setUp()
        self.pull_request(lambda: self.write(*paths))
        return self.answer()

    def test_skips_only_paths_the_app_build_never_reads(self):
        self.assertEqual(self.answer_for(
            "docs/guide.md", "hub/src/main.rs", "fixtures/day.json", "tools/contract/check.py",
            "scripts/lint.sh", ".github/ISSUE_TEMPLATE/bug.yml", ".github/PULL_REQUEST_TEMPLATE.md",
            ".github/CODEOWNERS", ".github/release.yml", "CHANGELOG.md", "CITATION.cff",
            ".clean-development.json", "docs/a name with spaces $(false).md"), "skip=true\n")

    def test_scans_build_inputs_and_unknown_paths(self):
        for path in ("Sources/TrackexCore/A.swift", "App/iOS/A.swift", "apple/Sources/MagraConfig.swift",
                     "AppTests/A.swift", "Tests/A.swift", "magra/app/MagraUI/Package.swift",
                     "Packages/magrathean-telemetry/README.md", "Config/Version.xcconfig", "Package.swift",
                     "Package.resolved", "project.yml", "LICENSE", "NOTICE", ".github/workflows/codeql.yml",
                     "scripts/swift-scan-needed.sh", "new-folder/a.txt", "unknown.txt", "docs",
                     "Sources/line\nbreak.md", "other\ndocs/a.md"):
            with self.subTest(path=path):
                self.assertEqual(self.answer_for(path), "skip=false\n")

    def test_one_build_input_among_docs_is_enough(self):
        self.assertEqual(self.answer_for("docs/a.md", "Sources/A.swift", "hub/b.rs"), "skip=false\n")

    def test_renamed_and_deleted_files(self):
        source, doc = "Sources/A.swift", "docs/a.md"
        cases = (
            (source, lambda: (self.repo / "docs").mkdir() or self.git("mv", source, "docs/A.swift"), "false"),
            (doc, lambda: (self.repo / "Sources").mkdir() or self.git("mv", doc, "Sources/a.md"), "false"),
            (source, lambda: self.git("rm", "-q", source), "false"),
            (doc, lambda: self.git("mv", doc, "docs/b.md"), "true"),
            (doc, lambda: self.git("rm", "-q", doc), "true"),
        )
        for number, (start, change, skip) in enumerate(cases):
            with self.subTest(case=number):
                self.setUp()
                self.pull_request(change, base=(start,))
                self.assertEqual(self.answer(), f"skip={skip}\n")

    def test_scans_on_every_other_event(self):
        self.pull_request(lambda: self.write("docs/a.md"))
        for event in ("push", "schedule", "workflow_dispatch", ""):
            with self.subTest(event=event):
                self.assertEqual(self.answer(event), "skip=false\n")

    def test_scans_when_the_paths_cannot_be_determined(self):
        outside = self.repo.parent / "outside"
        outside.mkdir()
        self.env["GIT_CEILING_DIRECTORIES"] = str(self.repo.parent.resolve())
        self.assertEqual(self.answer(cwd=outside), "skip=false\n", "not a checkout")
        self.assertEqual(self.answer(), "skip=false\n", "no commit")
        self.write("README.md")
        self.commit()
        self.write("docs/a.md")
        self.commit()
        self.assertEqual(self.answer(), "skip=false\n", "not a merge commit")

    def test_scans_a_shallow_checkout_without_parents(self):
        self.pull_request(lambda: self.write("docs/a.md"))
        shallow = self.repo.parent / "shallow"
        self.git("clone", "-q", "--depth", "1", self.repo.as_uri(), str(shallow))
        self.assertEqual(self.answer(cwd=shallow), "skip=false\n")

    def test_scans_an_empty_change(self):
        self.pull_request(lambda: None)
        self.assertEqual(self.answer(), "skip=false\n")


class WorkflowWiringTests(unittest.TestCase):
    def job(self, name):
        found = re.search(rf"^  {name}:\n(.*?)(?=^  [\w-]+:\n|\Z)", WORKFLOW, re.M | re.S)
        self.assertIsNotNone(found, name)
        return found.group(1)

    def test_adds_no_hosted_job_and_keeps_the_scans(self):
        jobs = WORKFLOW.split("\njobs:\n")[1]
        self.assertEqual(re.findall(r"^  ([\w-]+):$", jobs, re.M), ["analyze", "swift"])
        self.assertIn("language: [actions, python, rust]\n", self.job("analyze"))
        self.assertIn("languages: swift\n", self.job("swift"))

    def test_one_matrix_leg_reports_and_cannot_fail_its_scan(self):
        analyze = self.job("analyze")
        self.assertIn("swift_skip: ${{ steps.swift-scan.outputs.skip }}\n", analyze)
        self.assertIn("fetch-depth: 2\n", analyze)
        step = analyze.split("- id: swift-scan\n")[1].split("- uses:")[0]
        for line in ("if: matrix.language == 'actions'", "continue-on-error: true", "timeout-minutes: 5",
                     "EVENT: ${{ github.event_name }}",
                     'run: bash scripts/swift-scan-needed.sh "$EVENT" >> "$GITHUB_OUTPUT"'):
            self.assertIn(line + "\n", step)

    def test_swift_scan_runs_unless_a_pull_request_reported_a_skip(self):
        swift = self.job("swift")
        self.assertIn("needs: analyze\n", swift)
        self.assertIn("    if: ${{ !cancelled() && (github.event_name != 'pull_request' "
                      "|| needs.analyze.outputs.swift_skip != 'true') }}\n", swift)


if __name__ == "__main__":
    unittest.main()
