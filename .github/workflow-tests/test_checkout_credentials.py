"""Checkout token persistence (run: python3 -m unittest discover -s .github/workflow-tests).

actions/checkout writes the job token into .git/config unless told not to,
where any later step can read it. Every checkout sets
`persist-credentials: false` except the generate-screenshots write job, which
pushes a branch with that token and is pinned whole by
test_generate_screenshots.py (SEC-04, #472; SEC-11, #479).
"""
import pathlib
import unittest

import yaml

from test_generate_screenshots import WORKFLOW as SCREENSHOTS_WORKFLOW, WRITE_JOB

WORKFLOWS = pathlib.Path(__file__).resolve().parents[1] / "workflows"
PUSHES_WITH_CHECKOUT_TOKEN = {(SCREENSHOTS_WORKFLOW.name, WRITE_JOB)}


class CheckoutCredentials(unittest.TestCase):
    def test_checkouts_do_not_persist_the_token(self):
        for path in sorted(WORKFLOWS.glob("*.yml")):
            for job_id, job in yaml.safe_load(path.read_text())["jobs"].items():
                if (path.name, job_id) in PUSHES_WITH_CHECKOUT_TOKEN:
                    continue
                for step in job.get("steps", []):
                    if not step.get("uses", "").startswith("actions/checkout@"):
                        continue
                    with self.subTest(workflow=path.name, job=job_id):
                        self.assertIs(step.get("with", {}).get("persist-credentials"), False)


if __name__ == "__main__":
    unittest.main()
