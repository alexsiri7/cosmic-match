"""Deploy gates in ci.yml (run: python3 -m unittest discover -s .github/workflow-tests).

ci.yml accepts workflow_dispatch (the factory build-drift check dispatches it
on main), and a dispatched run has the same github.ref as a push. Any job or
step keyed on github.ref must therefore also require a push, or a dispatch
would publish to the Play Store / cut a release / notify prod (#271).

Play publishing runs only in jobs bound to a GitHub Environment, so the Play
secret is environment-scoped and production waits for a reviewer (SEC-07,
#310). The `release` job, which runs on every PR, must never take one.
"""
import pathlib
import re
import subprocess
import tempfile
import unittest

import yaml

WORKFLOWS = pathlib.Path(__file__).resolve().parents[1] / "workflows"
CI = WORKFLOWS / "ci.yml"
REPO = WORKFLOWS.parents[1]
PLAY_SECRET_WORKFLOWS = sorted(WORKFLOWS.glob("*.yml"))
PUSH_ONLY = "github.event_name == 'push'"
MAIN_ONLY = "github.ref == 'refs/heads/main'"
V_TAGS_ONLY = "startsWith(github.ref, 'refs/tags/v')"
RELEASE_PUSH_ONLY = f"{PUSH_ONLY} && ({MAIN_ONLY} || {V_TAGS_ONLY})"


def top_level_conjuncts(expr):
    """Split an Actions `if:` expression on `&&` outside parentheses."""
    parts, depth, start = [], 0, 0
    for i, ch in enumerate(expr):
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        elif depth == 0 and expr.startswith("&&", i):
            parts.append(expr[start:i])
            start = i + 2
    parts.append(expr[start:])
    return [p.strip() for p in parts]


def strings(node):
    """Every string value nested anywhere under a parsed YAML node."""
    if isinstance(node, str):
        yield node
    elif isinstance(node, dict):
        for value in node.values():
            yield from strings(value)
    elif isinstance(node, list):
        for value in node:
            yield from strings(value)


def ci_jobs():
    return yaml.safe_load(CI.read_text())["jobs"]


def ref_gated_conditions():
    """Every job- and step-level `if:` in ci.yml that mentions github.ref."""
    gated = {}
    for job_id, job in ci_jobs().items():
        if "github.ref" in str(job.get("if", "")):
            gated[(job_id, None)] = job["if"]
        for step in job.get("steps", []):
            if "github.ref" in str(step.get("if", "")):
                gated[(job_id, step["name"])] = step["if"]
    return gated


class ReleaseGate(unittest.TestCase):
    def test_ci_is_dispatchable(self):
        # PyYAML reads the bare `on:` key as boolean True.
        self.assertIn("workflow_dispatch", yaml.safe_load(CI.read_text())[True])

    def test_every_ref_gated_condition_requires_push(self):
        for (job_id, step), cond in ref_gated_conditions().items():
            with self.subTest(job=job_id, step=step):
                self.assertIn(PUSH_ONLY, top_level_conjuncts(cond))

    def test_publish_jobs_gate_on_their_ref(self):
        expected = {"publish-internal": MAIN_ONLY, "publish-production": V_TAGS_ONLY}
        for (job_id, step), cond in ref_gated_conditions().items():
            if job_id in expected:
                with self.subTest(job=job_id, step=step):
                    self.assertIn(expected[job_id], top_level_conjuncts(cond))

    def test_known_deploy_steps_are_ref_gated(self):
        self.assertLessEqual({
            ("publish-internal", None),
            ("publish-internal", "Publish to Play Store internal track (non-tag)"),
            ("publish-internal", "Notify prod landing"),
            ("publish-production", None),
            ("publish-production", "Publish to Play Store production (tag release)"),
            ("publish-production", "Create GitHub Release (tag pushes only)"),
            ("publish-production", "Notify prod landing"),
        }, ref_gated_conditions().keys())

    def test_play_secret_only_in_environment_jobs(self):
        for path in PLAY_SECRET_WORKFLOWS:
            for job_id, job in yaml.safe_load(path.read_text())["jobs"].items():
                if "secrets.PLAY_SERVICE_ACCOUNT_JSON" in str(job):
                    with self.subTest(workflow=path.name, job=job_id):
                        self.assertIn("environment", job)

    def test_publish_jobs_are_environment_gated(self):
        jobs = ci_jobs()
        self.assertEqual(jobs["publish-internal"]["environment"], "play-internal")
        self.assertEqual(jobs["publish-production"]["environment"], "production")
        homes = [
            job_id for job_id, job in jobs.items()
            for step in job.get("steps", [])
            if step.get("name") == "Publish to Play Store production (tag release)"
        ]
        self.assertEqual(homes, ["publish-production"])

    def test_publish_uploads(self):
        def step(job_id, name):
            [found] = [s for s in ci_jobs()[job_id]["steps"] if s.get("name") == name]
            return found["with"]

        internal = step("publish-internal", "Publish to Play Store internal track (non-tag)")
        self.assertEqual((internal["track"], internal["status"]), ("internal", "draft"))
        self.assertEqual(internal["releaseFiles"], "dist/app-release.aab")
        production = step("publish-production", "Publish to Play Store production (tag release)")
        self.assertEqual(production["track"], "production")
        self.assertEqual(production["releaseFiles"], "dist/app-release.aab")
        self.assertEqual(production["mappingFile"], "dist/mapping.txt")
        release = step("publish-production", "Create GitHub Release (tag pushes only)")
        self.assertEqual(
            release["files"].split(), ["dist/app-release.aab", "dist/app-release.apk"]
        )

    def test_release_job_secrets_require_a_release_push(self):
        # A dispatch can target any branch, so `!= 'pull_request'` would hand
        # that branch's build code the real secrets (SEC-02, #470).
        gated = r"^\$\{\{ " + re.escape(RELEASE_PUSH_ONLY) + r" && secrets\.\w+ \|\| '' \}\}$"
        secrets = [v for v in strings(ci_jobs()["release"]) if "secrets." in v]
        self.assertTrue(secrets)
        for value in secrets:
            with self.subTest(value=value):
                self.assertRegex(value.strip(), gated)

    def test_throwaway_signed_builds_are_never_published(self):
        jobs = ci_jobs()
        for job_id in ("publish-internal", "publish-production"):
            with self.subTest(job=job_id):
                self.assertIn(
                    "needs.release.outputs.used_real == 'yes'",
                    top_level_conjuncts(jobs[job_id]["if"]),
                )
        published = {"release-aab", "release-apk", "release-mapping"}
        uploads = [s for s in jobs["release"]["steps"] if "with" in s and "retention-days" in s["with"]]
        for step in uploads:
            with self.subTest(artifact=step["with"]["name"]):
                if step["with"]["name"] in published:
                    self.assertEqual(step["if"], "steps.keystore.outputs.used_real == 'yes'")
                else:
                    self.assertEqual(step["if"], "steps.keystore.outputs.used_real != 'yes'")
                    self.assertTrue(step["with"]["name"].endswith("-ci-throwaway"))
                    self.assertEqual(step["with"]["retention-days"], 7)

    def test_signing_material_is_deleted_however_the_release_job_ends(self):
        cleanup = ci_jobs()["release"]["steps"][-1]
        self.assertEqual(cleanup["if"], "always()")
        self.assertEqual(
            set(cleanup["run"].split()),
            {"rm", "-f", "android/cosmic-match-release.jks", "android/key.properties"},
        )

    def resolve_version(self, ref, run_number):
        [step] = [s for s in ci_jobs()["release"]["steps"] if s.get("name") == "Resolve version"]
        with tempfile.NamedTemporaryFile("r") as env, tempfile.NamedTemporaryFile("r") as out:
            subprocess.run(
                ["bash", "-euo", "pipefail", "-c", step["run"]],
                cwd=REPO,
                env={"GITHUB_REF": ref, "GH_RUN_NUMBER": str(run_number),
                     "GITHUB_ENV": env.name, "GITHUB_OUTPUT": out.name, "PATH": "/usr/bin:/bin"},
                check=True,
            )
            return dict(line.split("=", 1) for line in env.read().split())

    def test_tag_release_version_comes_from_the_tag_and_run_number(self):
        self.assertEqual(
            self.resolve_version("refs/tags/v1.4.0", 250),
            {"BUILD_NAME": "1.4.0", "BUILD_NUMBER": "1250"},
        )

    def test_untagged_release_version_name_comes_from_pubspec(self):
        pubspec_version = yaml.safe_load((REPO / "pubspec.yaml").read_text())["version"]
        resolved = self.resolve_version("refs/heads/main", 7)
        self.assertEqual(resolved["BUILD_NUMBER"], "1007")
        self.assertEqual(resolved["BUILD_NAME"], pubspec_version.partition("+")[0])

    def test_release_job_has_no_environment(self):
        self.assertNotIn("environment", ci_jobs()["release"])

    def test_job_permissions_are_least_privilege(self):
        # contents: write (cutting a GitHub Release) lives only behind the
        # reviewer-gated production environment.
        self.assertEqual(yaml.safe_load(CI.read_text())["permissions"], {"contents": "read"})
        jobs = ci_jobs()
        self.assertEqual(jobs["release"]["permissions"], {"contents": "read"})
        self.assertNotIn("permissions", jobs["publish-internal"])
        self.assertEqual(jobs["publish-production"]["permissions"], {"contents": "write"})
        writers = [
            job_id for job_id, job in jobs.items()
            if job.get("permissions", {}).get("contents") == "write"
        ]
        self.assertEqual(writers, ["publish-production"])

    def test_conjunct_split_respects_parentheses(self):
        self.assertEqual(
            top_level_conjuncts("a && (b || c && d) && e"),
            ["a", "(b || c && d)", "e"],
        )


if __name__ == "__main__":
    unittest.main()
