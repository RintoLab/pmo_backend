"""Check both image workflows locally; no registry or daemon is contacted."""

import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory
import unittest

import yaml


BACKEND = Path(__file__).resolve().parents[1]
VERSION = "1.2.3"
SHA = "1" * 40
OTHER_SHA = "2" * 40
DIGEST = "sha256:" + "a" * 64
OTHER_DIGEST = "sha256:" + "b" * 64
LABELS = {
    "backend": "elixir-1.20.2-erlang-29.0.4-debain-trixie-slim",
    "frontend": "node-24.10",
}


def workflow(root, file):
    # BaseLoader keeps Actions' `on` key as a string, not a YAML 1.1 boolean.
    return yaml.load((root / ".gitea/workflows" / file).read_text(), Loader=yaml.BaseLoader)


def run_step(job, name):
    return next(step["run"] for step in job["steps"] if step.get("name") == name)


class ImageReleaseTest(unittest.TestCase):
    def test_workflow_admission_and_runner_boundaries(self):
        for component, config in self.workflows.items():
            with self.subTest(component=component):
                self.assertEqual(config["on"], {"push": {"branches": ["main"], "tags": ["v*"]}})
                self.assertEqual(config["concurrency"], {
                    "group": "pmo-image-${{ github.ref }}", "cancel-in-progress": "false",
                })
                jobs = config["jobs"]
                self.assertEqual(set(jobs), {"compile", "build", "publish"})
                compile_, build, publish = (jobs[k] for k in ("compile", "build", "publish"))
                self.assertEqual(compile_["if"], "${{ !github.event.deleted }}")
                self.assertEqual(compile_["runs-on"], LABELS[component])
                image = (self.roots[component] / "Dockerfile").read_text()
                self.assertIn(f"FROM {compile_['container']} AS build\n", image)
                self.assertEqual(build["runs-on"], "image-builder")
                self.assertEqual(publish["runs-on"], "ubuntu-24.04")
                self.assertEqual(build["needs"], "compile")
                self.assertEqual(publish["needs"], ["compile", "build"])
                self.assertNotIn("if", build)  # Implicit success() dependency.
                self.assertNotIn("if", publish)
                for job in compile_, build:
                    self.assertNotIn("secrets.", str(job))
                self.assertEqual([s.get("uses") for s in build["steps"]], [
                    "actions/download-artifact@v4", None, "actions/upload-artifact@v4",
                ])
                self.assertEqual(build["steps"][0]["with"]["name"], "image-input")
                self.assertEqual(compile_["steps"][-1]["with"]["name"], "image-input")
                self.assertEqual(build["steps"][-1]["with"]["name"], "built-image")
                self.assertEqual(publish["steps"][0]["with"]["name"], "built-image")

    def test_compile_inputs_are_packaged_without_recompiling_or_pushing(self):
        scripts = {
            "npm": 'test "$*" = "--prefix apps/rinto_pmo/priv/notify ci --omit=dev --ignore-scripts"',
            "mix": '''if [[ "$*" = 'release pmo_backend' ]]; then
  mkdir -p _build/prod/rel/pmo_backend/bin
  cp /bin/true _build/prod/rel/pmo_backend/bin/pmo_backend
fi''',
            "corepack": '''case "$*" in
  'pnpm@11.18.0 install --frozen-lockfile'|'pnpm@11.18.0 test') ;;
  'pnpm@11.18.0 run build') mkdir dist; echo built >dist/index.html ;;
  *) exit 99 ;;
esac''',
            "uname": 'test "$*" = -m; echo x86_64',
            "docker": '''[[ "$1" == buildx ]]
case "$2" in
  create|rm) ;;
  build)
    for arg in "$@"; do
      case "$arg" in
        --push|--load|type=registry*) exit 99 ;;
        build=*) test -f "${arg#build=}/$EXPECTED_INPUT"; found=1 ;;
      esac
    done
    test "$found" = 1
    test -f "${@: -1}/Dockerfile"
    touch image-output/image.tar
    ;;
  *) exit 99 ;;
esac''',
        }
        names = {
            "frontend": ("Test, compile and archive packaging inputs", "app/dist/index.html"),
            "backend": ("Compile the Linux release and archive packaging inputs",
                        "src/_build/prod/rel/pmo_backend/bin/pmo_backend"),
        }
        for component, (step, expected) in names.items():
            with self.subTest(component=component), TemporaryDirectory() as tmp:
                root = Path(tmp)
                src = self.roots[component]
                (root / "Dockerfile").write_bytes((src / "Dockerfile").read_bytes())
                (root / "deploy/nginx").mkdir(parents=True)
                for f in (src / "deploy/nginx").glob("*.conf*"):
                    (root / "deploy/nginx" / f.name).write_bytes(f.read_bytes())
                env = self.mock_env(root, scripts, EXPECTED_INPUT=expected)
                jobs = self.workflows[component]["jobs"]
                self.assert_ok(self.run_shell(run_step(jobs["compile"], step), root, env))
                with tarfile.open(root / "image-input.tar") as archive:
                    self.assertIn("context/Dockerfile", archive.getnames())
                    artifact = archive.getmember(f"compiled/{expected}")
                    if component == "backend":
                        self.assertTrue(artifact.mode & 0o111)
                    else:
                        self.assertIn("context/deploy/nginx/compose-upstream.conf", archive.getnames())
                (root / "handoff").mkdir()
                (root / "image-input.tar").rename(root / "handoff/image-input.tar")
                self.assert_ok(self.run_shell(run_step(jobs["build"],
                                                       "Assemble the image without compiling or pushing"), root, env))
                self.assertTrue((root / "image-output/image.tar").is_file())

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
            ("missing push credentials", "refs/heads/main", False, {"REGISTRY_TOKEN": ""}),
            ("bad Buildx metadata", "refs/heads/main", False, {"metadata_digest": "bad"}),
            ("wrong OCI archive", "refs/heads/main", False, {"archive_digest": OTHER_DIGEST}),
        ]
        for component in self.workflows:
            for name, ref, expected, overrides in cases:
                with self.subTest(component=component, case=name):
                    self.check_release(component, ref, expected, **overrides)
            with self.subTest(component=component, case="digest mismatch"):
                self.check_release(component, "refs/heads/main", "latest", MOCK_DIGEST=OTHER_DIGEST)
        self.check_release("frontend", "refs/heads/main", False, package_version="1.2.4")

    def check_release(self, component, ref, expected, version=VERSION, package_version=None,
                      metadata_digest=DIGEST, archive_digest=DIGEST, **overrides):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "VERSION").write_text(version + "\n")
            (root / "package.json").write_text('{"version": "%s"}\n' % (package_version or version))
            (root / "deploy").mkdir()
            (root / "deploy/validate_version.sh").write_bytes(
                (BACKEND / "deploy/validate_version.sh").read_bytes())
            (root / "image-output").mkdir()
            (root / "image-output/metadata.json").write_text(
                '{"containerimage.digest":"%s"}\n' % metadata_digest)
            with tarfile.open(root / "image-output/image.tar", "w") as archive:
                manifest = json.dumps({"manifests": [{"digest": archive_digest}]}).encode()
                index = tarfile.TarInfo("index.json")
                index.size = len(manifest)
                archive.addfile(index, io.BytesIO(manifest))
            env = self.mock_env(root, {
                "git": '''case "$*" in
  'rev-parse HEAD') echo "$MOCK_HEAD" ;;
  "ls-remote --exit-code $GITHUB_SERVER_URL/$GITHUB_REPOSITORY.git refs/heads/main")
    test -n "$MOCK_TIP"
    printf '%s\\trefs/heads/main\\n' "$MOCK_TIP" ;;
  *) exit 99 ;;
esac''',
                "skopeo": '''case "$1" in
  login) [[ "${@: -1}" == gitea.kenton.wang ]]; echo login >> "$REGISTRY_LOG" ;;
  copy)
    test "$2" = --preserve-digests
    test "$5" = --digestfile
    test "$7" = oci-archive:image-output/image.tar
    echo "$8" >> "$REGISTRY_LOG"
    printf '%s\\n' "$MOCK_DIGEST" > "$6" ;;
  *) exit 99 ;;
esac''',
            }, GITHUB_REF=ref, **overrides)
            jobs = self.workflows[component]["jobs"]
            result = self.run_shell(run_step(jobs["compile"], "Check VERSION and determine the image tag"),
                                    root, env)
            if result.returncode == 0:
                outputs = dict(line.split("=", 1) for line in (root / "outputs").read_text().splitlines())
                env.update(VERSION=outputs["version"], TAG=outputs["tag"])
                result = self.run_shell(run_step(jobs["publish"], "Publish the OCI image and record its digest"),
                                        root, env)

            bad_digest = env["MOCK_DIGEST"] != DIGEST
            self.assertEqual(result.returncode, 1 if expected is False or bad_digest else 0, result.stderr)
            registry_log = root / "registry.log"
            if expected:
                image = f"gitea.kenton.wang/rinto/pmo_{component}"
                self.assertEqual(registry_log.read_text().splitlines(), ["login", f"docker://{image}:{expected}"])
                if bad_digest:
                    self.assertNotIn("Deploy image:", result.stdout)
                    self.assertIn("does not match", result.stderr)
                else:
                    self.assertIn(f"Deploy image: {image}@{DIGEST}", result.stdout)
            else:
                self.assertFalse(registry_log.exists(), "a skipped or rejected run accessed the registry")

    @staticmethod
    def mock_env(root, commands, **overrides):
        for cmd, script in commands.items():
            executable = root / cmd
            executable.write_text("#!/bin/bash\nset -eu\n" + script + "\n")
            executable.chmod(0o700)
        env = dict(PATH=f"{root}:{os.environ['PATH']}", GITHUB_SHA=SHA, GITHUB_RUN_ID="34",
                   GITHUB_SERVER_URL="https://gitea.kenton.wang", GITHUB_REPOSITORY="Rinto/pmo_example",
                   VERSION=VERSION, GITHUB_OUTPUT=str(root / "outputs"), MOCK_HEAD=SHA, MOCK_TIP=SHA,
                   MOCK_DIGEST=DIGEST, REGISTRY_LOG=str(root / "registry.log"), REGISTRY_USER="test",
                   REGISTRY_TOKEN="test")
        env.update(overrides)
        return env

    @staticmethod
    def run_shell(script, root, env):
        return subprocess.run(["bash", "-c", script], cwd=root, env=env, text=True,
                              capture_output=True, timeout=15)

    def assert_ok(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(f"usage: {sys.argv[0]} <frontend checkout>")
    frontend = Path(sys.argv[1])
    ImageReleaseTest.roots = {"backend": BACKEND, "frontend": frontend}
    ImageReleaseTest.workflows = {
        "backend": workflow(BACKEND, "release.yml"),
        "frontend": workflow(frontend, "build.yml"),
    }
    unittest.main(argv=sys.argv[:1], verbosity=2)
