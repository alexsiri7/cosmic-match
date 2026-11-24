"""Token isolation in generate-screenshots.yml (run: python3 -m unittest discover -s .github/workflow-tests).

`flutter pub get` and `flutter test` run package and branch code, so the job
that runs them must hold a read-only token that is not persisted to
.git/config. The job holding the write token runs no repository code: it only
downloads the recorded goldens, copies them by name, commits and opens a PR
(SEC-04, #472).
"""
import pathlib
import re
import unittest

import yaml

WORKFLOW = pathlib.Path(__file__).resolve().parents[1] / "workflows" / "generate-screenshots.yml"
MAIN_ONLY = "github.ref == 'refs/heads/main'"
SCREENSHOTS = [f"{device}_{i}" for device in ("phone", "tablet7", "tablet10") for i in (1, 2, 3)]
CHECKOUT = "actions/checkout@"
DOWNLOAD = "actions/download-artifact@"
# Commands a write-job script may run: runner tools only.
RUNNER_COMMANDS = {"for", "do", "done", "cp", "git", "echo", "exit", "BRANCH", "date", "gh"}
# Splits a script into the simple commands it runs: on newlines, `;`, `&`,
# `&&`, `|`, `||`, and command substitution.
COMMAND_BOUNDARY = re.compile(r"[\n;&|`]|\$\(")


def load():
    return yaml.safe_load(WORKFLOW.read_text())


class GenerateScreenshots(unittest.TestCase):
    def test_dispatch_on_main_only(self):
        workflow = load()
        # PyYAML reads the bare `on:` key as boolean True.
        self.assertEqual(list(workflow[True]), ["workflow_dispatch"])
        self.assertEqual(sorted(workflow["jobs"]), ["open-pr", "record"])
        for job_id, job in workflow["jobs"].items():
            with self.subTest(job=job_id):
                self.assertEqual(job["if"], MAIN_ONLY)

    def test_record_job_is_read_only(self):
        job = load()["jobs"]["record"]
        self.assertEqual(job["permissions"], {"contents": "read"})
        checkout = job["steps"][0]
        self.assertTrue(checkout["uses"].startswith(CHECKOUT))
        self.assertIs(checkout["with"]["persist-credentials"], False)
        self.assertIn("flutter test --update-goldens test/screenshot/", [s.get("run") for s in job["steps"]])
        upload = job["steps"][-1]
        self.assertTrue(upload["uses"].startswith("actions/upload-artifact@"))
        self.assertEqual(upload["with"]["path"], "test/screenshot/goldens/")

    def test_write_job_runs_no_repository_code(self):
        job = load()["jobs"]["open-pr"]
        self.assertEqual(job["needs"], "record")
        self.assertEqual(job["permissions"], {"contents": "write", "pull-requests": "write"})
        actions = [s["uses"].split("@")[0] for s in job["steps"] if "uses" in s]
        self.assertEqual(actions, ["actions/checkout", "actions/download-artifact"])
        download = next(s for s in job["steps"] if s.get("uses", "").startswith(DOWNLOAD))
        self.assertEqual(download["with"]["name"], "screenshot-goldens")
        # The artifact lands outside the checkout and is copied in by name only.
        self.assertTrue(download["with"]["path"].startswith("${{ runner.temp }}"))
        for step in job["steps"]:
            script = step.get("run", "").replace("\\\n", " ")
            for command in filter(None, (c.strip() for c in COMMAND_BOUNDARY.split(script))):
                with self.subTest(command=command):
                    self.assertIn(re.split(r"[\s=]", command)[0], RUNNER_COMMANDS)

    def test_all_nine_screenshots_are_copied(self):
        copy = next(s for s in load()["jobs"]["open-pr"]["steps"] if s.get("name") == "Copy goldens into the repository")
        self.assertIn(f"for name in {' '.join(SCREENSHOTS)}; do", copy["run"])
        self.assertIn('"test/screenshot/goldens/$name.png"', copy["run"])
        self.assertIn('"store-listing/screenshots/$name.png"', copy["run"])


if __name__ == "__main__":
    unittest.main()
