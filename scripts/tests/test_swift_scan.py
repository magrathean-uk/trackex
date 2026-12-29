"""Tests for scripts/swift-scan-needed.sh and its use in .github/workflows/codeql.yml."""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import textwrap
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


def filter_step():
    """The text of the path filter step, and the shell script it runs."""
    step = WORKFLOW.split("- id: swift-scan\n")[1].split("      - uses:")[0]
    return step, textwrap.dedent(step.split("run: |\n")[1])


class WorkflowStepTests(unittest.TestCase):
    """Runs the step's own script, as GitHub's default shell does, on synthetic pull request checkouts."""

    setUp = SwiftScanNeededTests.setUp
    git = SwiftScanNeededTests.git
    write = SwiftScanNeededTests.write
    commit = SwiftScanNeededTests.commit
    pull_request = SwiftScanNeededTests.pull_request

    HELPER = "scripts/swift-scan-needed.sh"

    def put(self, text):
        file = self.repo / self.HELPER
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def merge(self, change=lambda: None, helper=None, paths=("docs/a.md",)):
        """A pull request whose base holds the given helper (the real one by default, none if empty)."""
        self.setUp()
        helper = SCRIPT.read_text() if helper is None else helper
        if helper:
            self.put(helper)
        self.pull_request(lambda: self.write(*paths) or change())

    def rev(self, name):
        return subprocess.run(["git", "rev-parse", name], cwd=self.repo, env=self.env, check=True,
                              capture_output=True, text=True).stdout.strip()

    def run_step(self, event="pull_request", head=None, cwd=None, timeout=60):
        """Returns the exit status and what the step wrote to GITHUB_OUTPUT."""
        temp = Path(tempfile.mkdtemp(dir=self.repo.parent))
        output = temp / "output"
        output.touch()
        env = dict(self.env, EVENT=event, HEAD_SHA=self.rev("HEAD^2") if head is None else head,
                   RUNNER_TEMP=str(temp), GITHUB_OUTPUT=str(output))
        try:
            status = subprocess.run(["bash", "-e", "-c", filter_step()[1]], cwd=cwd or self.repo, env=env,
                                    capture_output=True, timeout=timeout).returncode
        except subprocess.TimeoutExpired:
            status = None
        return status, output.read_text()

    def assert_scans(self, **arguments):
        self.assertNotIn("skip=true", self.run_step(**arguments)[1])

    def test_skips_a_safe_pull_request_in_a_checkout_of_depth_two(self):
        self.merge()
        self.assertEqual(self.run_step(), (0, "skip=true\n"))
        shallow = self.repo.parent / "shallow"
        self.git("clone", "-q", "--depth", "2", self.repo.as_uri(), str(shallow))
        self.assertEqual(self.run_step(cwd=shallow), (0, "skip=true\n"))

    def test_scans_a_pull_request_that_changes_the_app(self):
        self.merge(paths=("docs/a.md", "Sources/A.swift"))
        self.assertEqual(self.run_step(), (0, ""))

    def test_never_runs_the_helper_of_the_checkout(self):
        self.merge()
        marker = self.repo.parent / "ran"
        self.put(f"touch '{marker}'\necho skip=false\n")
        self.assertEqual(self.run_step(), (0, "skip=true\n"))
        self.assertFalse(marker.exists())

    def test_scans_when_the_pull_request_introduces_or_changes_the_helper(self):
        marker = self.repo.parent / "ran"
        forged = f"touch '{marker}'\necho skip=true\n"
        cases = {
            "introduced": ("", lambda: self.put(forged)),
            "introduced unchanged": ("", lambda: self.put(SCRIPT.read_text())),
            "modified": (None, lambda: self.put(forged)),
            "mode only": (None, lambda: self.git("add", self.HELPER) or
                          self.git("update-index", "--chmod=+x", self.HELPER) or
                          (self.repo / self.HELPER).chmod(0o755)),
            "removed": (None, lambda: self.git("rm", "-q", self.HELPER)),
            "absent from both": ("", lambda: None),
        }
        for name, (base, change) in cases.items():
            with self.subTest(case=name):
                self.merge(change, helper=base)
                self.assertEqual(self.run_step(), (0, ""))
                self.assertFalse(marker.exists())

    def test_scans_when_the_base_helper_is_a_link(self):
        self.setUp()
        (self.repo / "scripts").mkdir()
        (self.repo / self.HELPER).symlink_to("elsewhere.sh")
        self.pull_request(lambda: self.write("docs/a.md"))
        self.assertEqual(self.run_step(), (0, ""))

    def test_scans_unless_the_base_helper_succeeds_with_exactly_skip_true(self):
        for name, helper in (("fails after answering", "echo skip=true\nexit 1\n"),
                             ("says more", "echo skip=true\necho skip=false\n"),
                             ("says something else", "echo skip=yes\n"),
                             ("says nothing", "true\n"),
                             ("does not parse", "if\n")):
            with self.subTest(case=name):
                self.merge(helper=helper)
                self.assert_scans()

    def test_reports_nothing_when_stopped_part_way(self):
        self.merge(helper="echo skip=true\nexec sleep 30\n")
        self.assertEqual(self.run_step(timeout=3), (None, ""))

    def test_scans_when_the_base_cannot_be_read(self):
        self.merge()
        blob = self.rev(f"HEAD^1:{self.HELPER}")
        (self.repo / ".git" / "objects" / blob[:2] / blob[2:]).unlink()
        status, output = self.run_step()
        self.assertNotEqual(status, 0)
        self.assertEqual(output, "")

    def test_scans_an_unexpected_comparison(self):
        self.merge()
        for name, head in (("another head", self.rev("HEAD^1")), ("no head", "")):
            with self.subTest(case=name):
                self.assert_scans(head=head)
        shallow = self.repo.parent / "shallow"
        self.git("clone", "-q", "--depth", "1", self.repo.as_uri(), str(shallow))
        self.assert_scans(cwd=shallow)
        head = self.rev("HEAD^2")
        self.git("checkout", "-q", "change")
        self.assert_scans(head=head)

    def test_scans_a_merge_of_more_than_two_commits(self):
        self.merge()
        head = self.rev("HEAD^2")
        tree = self.rev("HEAD^{tree}")
        third = subprocess.run(["git", "commit-tree", tree, "-m", "synthetic"], cwd=self.repo, env=self.env,
                               check=True, capture_output=True, text=True).stdout.strip()
        octopus = subprocess.run(["git", "commit-tree", tree, "-p", "HEAD^1", "-p", head, "-p", third, "-m", "synthetic"],
                                 cwd=self.repo, env=self.env, check=True, capture_output=True, text=True).stdout.strip()
        self.git("reset", "-q", "--hard", octopus)
        self.assert_scans(head=head)

    def test_scans_on_every_other_event(self):
        self.merge()
        for event in ("push", "schedule", "workflow_dispatch", ""):
            with self.subTest(event=event):
                self.assertEqual(self.run_step(event=event), (0, ""))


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
        step, script = filter_step()
        for line in ("if: matrix.language == 'actions'", "continue-on-error: true", "timeout-minutes: 5",
                     "EVENT: ${{ github.event_name }}",
                     "HEAD_SHA: ${{ github.event.pull_request.head.sha }}"):
            self.assertIn(line + "\n", step)
        self.assertNotIn("bash scripts/", WORKFLOW)
        self.assertNotIn("${{", script)

    def test_swift_scan_runs_unless_a_pull_request_reported_a_skip(self):
        swift = self.job("swift")
        self.assertIn("needs: analyze\n", swift)
        self.assertIn("    if: ${{ !cancelled() && (github.event_name != 'pull_request' "
                      "|| needs.analyze.outputs.swift_skip != 'true') }}\n", swift)


if __name__ == "__main__":
    unittest.main()
