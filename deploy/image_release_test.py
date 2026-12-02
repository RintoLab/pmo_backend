"""Check both image workflows locally; see deploy/compose/README.md."""

import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

import yaml


BACKEND = Path(__file__).resolve().parents[1]
VERSION = "1.2.3"
SHA = "1" * 40
OTHER_SHA = "2" * 40
DIGEST = "sha256:" + "a" * 64


def workflow(root, file):
    # BaseLoader keeps Actions' `on` key as a string, not a YAML 1.1 boolean.
    return yaml.load((root / ".gitea/workflows" / file).read_text(), Loader=yaml.BaseLoader)


class ImageReleaseTest(unittest.TestCase):
    def test_workflow_admission(self):
        for component, config in self.workflows.items():
            with self.subTest(component=component):
                # No PR, manual, ordinary-branch or non-v* tag triggers.
                self.assertEqual(config["on"], {"push": {"branches": ["main"], "tags": ["v*"]}})
                self.assertEqual(config["concurrency"], {
                    "group": "pmo-image-${{ github.ref }}", "cancel-in-progress": "false",
                })
                jobs = config["jobs"]
                self.assertEqual(jobs["build"]["runs-on"], "image-builder")
                first = jobs["test" if component == "frontend" else "build"]
                self.assertEqual(first["if"], "${{ !github.event.deleted }}")
                if component == "frontend":
                    self.assertEqual(jobs["test"]["runs-on"], "node-24.10")
                    self.assertEqual(jobs["build"]["needs"], "test")
                    self.assertNotIn("if", jobs["build"])  # Implicit success() dependency.

    def test_publish_matrix(self):
        # outcome: a tag to push, a successful skip (None), or a rejection (False).
        cases = [
            ("main", "refs/heads/main", "latest", {}),
            ("matching tag", f"refs/tags/v{VERSION}", f"v{VERSION}", {"MOCK_TIP": OTHER_SHA}),
            ("mismatched tag", "refs/tags/v1.2.4", False, {}),
            ("noncanonical tag and VERSION", "refs/tags/v01.2.3", False, {"version": "01.2.3"}),
            ("ordinary branch", "refs/heads/feature", False, {}),
            ("PR ref", "refs/pull/123/merge", False, {}),
            ("superseded main", "refs/heads/main", None, {"MOCK_TIP": OTHER_SHA}),
            ("failed remote tip lookup", "refs/heads/main", False, {"MOCK_TIP": ""}),
            ("wrong checkout", "refs/heads/main", False, {"MOCK_HEAD": OTHER_SHA}),
        ]
        for component, config in self.workflows.items():
            for name, ref, expected, overrides in cases:
                with self.subTest(component=component, case=name):
                    self.check_release(component, config, ref, expected, **overrides)
        self.check_release("frontend", self.workflows["frontend"], "refs/heads/main", False,
                           package_version="1.2.4")

    def check_release(self, component, config, ref, expected, version=VERSION,
                      package_version=None, **overrides):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "VERSION").write_text(version + "\n")
            (root / "package.json").write_text('{"version": "%s"}\n' % (package_version or version))
            (root / "deploy").mkdir()
            (root / "deploy/validate_version.sh").write_bytes(
                (BACKEND / "deploy/validate_version.sh").read_bytes())
            for cmd, script in {
                "git": '''case "$*" in
  'rev-parse HEAD') echo "$MOCK_HEAD" ;;
  'ls-remote --exit-code origin refs/heads/main')
    test -n "$MOCK_TIP"
    printf '%s\\trefs/heads/main\\n' "$MOCK_TIP" ;;
  *) exit 99 ;;
esac''',
                "docker": '''case "$1 $2" in
  'login gitea.kenton.wang') echo login >> "$DOCKER_LOG" ;;
  'buildx build')
    test "$3 $4" = '--push --tag'
    printf '%s\\n' "$5" >> "$DOCKER_LOG"
    while [[ "$1" != --metadata-file ]]; do shift; done
    printf '{"containerimage.digest":"%s"}\\n' "$MOCK_DIGEST" > "$2" ;;
  *) exit 99 ;;
esac''',
            }.items():
                executable = root / cmd
                executable.write_text("#!/bin/bash\nset -eu\n" + script + "\n")
                executable.chmod(0o700)

            docker_log = root / "docker.log"
            output = root / "output"
            env = dict(PATH=f"{root}:{os.environ['PATH']}", GITHUB_SHA=SHA, GITHUB_REF=ref,
                       GITHUB_OUTPUT=str(output), MOCK_HEAD=SHA, MOCK_TIP=SHA, MOCK_DIGEST=DIGEST,
                       DOCKER_LOG=str(docker_log), REGISTRY_USER="test", REGISTRY_TOKEN="test")
            env.update(overrides)

            def run(script):
                return subprocess.run(["bash", "-c", script], cwd=root, env=env, text=True,
                                      capture_output=True, timeout=15)

            jobs = config["jobs"]
            result = None
            if component == "frontend":
                version_step = next(step for step in jobs["test"]["steps"] if step.get("id") == "version")
                result = run(version_step["run"])
                if result.returncode == 0:
                    outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
                    env.update(VERSION=outputs["version"], TAG=outputs["tag"])
            if result is None or result.returncode == 0:
                publish = next(step for step in jobs["build"]["steps"] if "run" in step)
                result = run(publish["run"])

            self.assertEqual(result.returncode, 1 if expected is False else 0, result.stderr)
            if expected:
                image = f"gitea.kenton.wang/rinto/pmo_{component}"
                self.assertEqual(docker_log.read_text().splitlines(), ["login", f"{image}:{expected}"])
                self.assertIn(f"Deploy image: {image}@{DIGEST}", result.stdout)
            else:
                self.assertFalse(docker_log.exists(), "a skipped or rejected run reached Docker")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(f"usage: {sys.argv[0]} <frontend checkout>")
    ImageReleaseTest.workflows = {
        "backend": workflow(BACKEND, "release.yml"),
        "frontend": workflow(Path(sys.argv[1]), "build.yml"),
    }
    unittest.main(argv=sys.argv[:1], verbosity=2)
