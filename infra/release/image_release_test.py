"""Check both image workflows locally; no registry or daemon is contacted."""

import os
from pathlib import Path
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory
import unittest

import yaml


BACKEND = Path(__file__).resolve().parents[2]
VERSION = "1.2.3"
SHA = "1" * 40
OTHER_SHA = "2" * 40
DIGEST = "sha256:" + "a" * 64
LABELS = {
    "backend": "elixir-1.20.2-erlang-29.0.4-debain-trixie-slim",
    "frontend": "node-24.10",
}
INPUTS = {
    "backend": ("Compile the Linux release and archive packaging inputs",
                "src/_build/prod/rel/pmo_backend/bin/pmo_backend"),
    "frontend": ("Test, compile and archive packaging inputs", "app/dist/index.html"),
}
DOCKER = '''test -d "$DOCKER_CONFIG"
case "$1 $2" in
  'buildx create') echo create >> "$REGISTRY_LOG" ;;
  'buildx rm') echo cleanup >> "$REGISTRY_LOG" ;;
  'login gitea.kenton.wang')
    test "$3 $4 $5" = "--username $REGISTRY_USER --password-stdin"
    test "$(cat)" = "$REGISTRY_TOKEN"
    echo login >> "$REGISTRY_LOG" ;;
  'buildx build')
    test -f "${@: -1}/Dockerfile"
    push=0 target= metadata= compiled=
    while (( $# )); do
      case "$1" in
        --push) push=1 ;;
        --tag) shift; target="$1" ;;
        --metadata-file) shift; metadata="$1" ;;
        --build-context) shift; [[ "$1" == build=* ]]; compiled="${1#build=}" ;;
        --output|--load) exit 99 ;;
      esac
      shift
    done
    test "$push" = 1
    test -n "$target" && test -n "$metadata"
    test "$(stat -c %a "$compiled/$EXPECTED_INPUT")" = "$EXPECTED_MODE"
    echo "$target" >> "$REGISTRY_LOG"
    if [[ "$MOCK_PUSH_FAIL" == true ]]; then exit 1; fi
    printf '{"containerimage.digest":"%s"}\\n' "$MOCK_DIGEST" > "$metadata" ;;
  *) exit 99 ;;
esac'''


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
                self.assertEqual(set(jobs), {"compile", "build"})
                compile_, build = jobs["compile"], jobs["build"]
                self.assertEqual(compile_["if"], "${{ !github.event.deleted }}")
                self.assertEqual(compile_["runs-on"], LABELS[component])
                image = (self.roots[component] / "infra/release/Dockerfile").read_text()
                self.assertIn(f"FROM {compile_['container']} AS build\n", image)
                self.assertEqual(build["runs-on"], "image-builder")
                self.assertEqual(build["needs"], "compile")
                self.assertNotIn("if", build)  # Implicit success() dependency.
                self.assertNotIn("secrets.", str(compile_))
                self.assertNotIn("PACKAGE_PUBLISH_", str(compile_))
                self.assertEqual(run_step(compile_, "Check VERSION and determine the image tag"),
                                 "bash infra/release/check-version.sh")
                self.assertEqual(run_step(compile_, INPUTS[component][0]),
                                 "bash infra/release/compile.sh")
                self.assertEqual([s.get("uses") for s in build["steps"]], [
                    "actions/checkout@v4", "actions/download-artifact@v4", None,
                ])
                self.assertEqual(build["steps"][0]["with"], {"persist-credentials": "false"})
                self.assertEqual(build["steps"][1]["with"]["name"], "image-input")
                self.assertEqual(compile_["steps"][-1]["with"]["name"], "image-input")
                self.assertEqual(build["steps"][-1]["run"], "bash infra/release/publish.sh")
                self.assertEqual(build["steps"][-1]["env"], {
                    "VERSION": "${{ needs.compile.outputs.version }}",
                    "TAG": "${{ needs.compile.outputs.tag }}",
                    "REGISTRY_USER": "${{ vars.PACKAGE_PUBLISH_USER }}",
                    "REGISTRY_TOKEN": "${{ secrets.PACKAGE_PUBLISH_TOKEN }}",
                })

    def test_compile_archives_only_packaging_inputs(self):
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
        }
        browser_config_inputs = (
            "src/runtime-config.mjs",
            "infra/release/nginx/write-config.mjs",
            "infra/release/nginx/40-browser-config.sh",
        )
        for component, (step, expected) in INPUTS.items():
            with self.subTest(component=component), TemporaryDirectory() as tmp:
                root = Path(tmp)
                src = self.roots[component]
                (root / "infra/release").mkdir(parents=True)
                (root / "infra/release/Dockerfile").write_bytes(
                    (src / "infra/release/Dockerfile").read_bytes())
                if component == "frontend":
                    (root / "infra/release/nginx").mkdir(parents=True)
                    for f in (src / "infra/release/nginx").glob("*.conf*"):
                        (root / "infra/release/nginx" / f.name).write_bytes(f.read_bytes())
                    for name in browser_config_inputs:
                        (root / name).parent.mkdir(parents=True, exist_ok=True)
                        (root / name).write_bytes((src / name).read_bytes())
                (root / ".env").touch()
                env = self.mock_env(root, scripts)
                result = self.run_script(src / "infra/release/compile.sh", root, env)
                self.assertEqual(result.returncode, 0, result.stderr)
                with tarfile.open(root / "image-input.tar") as archive:
                    self.assertIn("context/Dockerfile", archive.getnames())
                    self.assertTrue(all(p in {"context", "compiled"} or p.startswith(("context/", "compiled/"))
                                        for p in archive.getnames()))
                    self.assertFalse(any(Path(p).name == ".env" for p in archive.getnames()))
                    artifact = archive.getmember(f"compiled/{expected}")
                    if component == "backend":
                        self.assertTrue(artifact.mode & 0o111)
                    else:
                        self.assertIn("context/infra/release/nginx/compose-upstream.conf", archive.getnames())
                        for name in browser_config_inputs:
                            self.assertIn(f"context/{name}", archive.getnames())

    def test_publish_matrix(self):
        # Outcome: push the tag, skip without Docker (None), or reject before Docker (False).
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
            ("missing publish username", "refs/heads/main", False, {
                "REGISTRY_USER": "", "error": "missing Actions variable PACKAGE_PUBLISH_USER",
            }),
            ("missing publish token", "refs/heads/main", False, {
                "REGISTRY_TOKEN": "", "error": "missing Actions secret PACKAGE_PUBLISH_TOKEN",
            }),
            ("bad Buildx metadata", "refs/heads/main", "latest", {"MOCK_DIGEST": "bad"}),
            ("registry rejected push", "refs/heads/main", "latest", {"MOCK_PUSH_FAIL": "true"}),
        ]
        for component in self.workflows:
            for name, ref, expected, overrides in cases:
                with self.subTest(component=component, case=name):
                    self.check_release(component, ref, expected, **overrides)
        self.check_release("frontend", "refs/heads/main", False, package_version="1.2.4")

    def check_release(self, component, ref, expected, version=VERSION, package_version=None,
                      error=None, **overrides):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "VERSION").write_text(version + "\n")
            (root / "package.json").write_text('{"version": "%s"}\n' % (package_version or version))
            (root / "handoff").mkdir()
            _, expected_input = INPUTS[component]
            compiled = root / "compiled" / expected_input
            compiled.parent.mkdir(parents=True)
            compiled.touch()
            mode = 0o755 if component == "backend" else 0o644
            compiled.chmod(mode)
            (root / "context").mkdir()
            (root / "context/Dockerfile").touch()
            with tarfile.open(root / "handoff/image-input.tar", "w") as archive:
                archive.add(root / "context", arcname="context")
                archive.add(root / "compiled", arcname="compiled")
            env = self.mock_env(root, {
                "git": '''case "$*" in
  'rev-parse HEAD') echo "$MOCK_HEAD" ;;
  "ls-remote --exit-code $GITHUB_SERVER_URL/$GITHUB_REPOSITORY.git refs/heads/main")
    test -n "$MOCK_TIP"
    printf '%s\\trefs/heads/main\\n' "$MOCK_TIP" ;;
  *) exit 99 ;;
esac''',
                "docker": DOCKER,
            }, GITHUB_REF=ref, EXPECTED_INPUT=expected_input, EXPECTED_MODE=f"{mode:o}", **overrides)
            src = self.roots[component]
            result = self.run_script(src / "infra/release/check-version.sh", root, env)
            if result.returncode == 0:
                outputs = dict(line.split("=", 1) for line in (root / "outputs").read_text().splitlines())
                env.update(VERSION=outputs["version"], TAG=outputs["tag"])
                result = self.run_script(src / "infra/release/publish.sh", root, env)

            published = bool(expected and env["MOCK_DIGEST"] == DIGEST and env["MOCK_PUSH_FAIL"] == "false")
            self.assertEqual(result.returncode, 0 if expected is None or published else 1, result.stderr)
            if error is not None:
                self.assertIn(error, result.stderr)
            registry_log = root / "registry.log"
            if expected:
                image = f"gitea.kenton.wang/rinto/pmo_{component}"
                self.assertEqual(registry_log.read_text().splitlines(),
                                 ["create", "login", f"{image}:{expected}", "cleanup"])
                if published:
                    self.assertIn(f"Deploy image: {image}@{DIGEST}", result.stdout)
                else:
                    self.assertNotIn("Deploy image:", result.stdout)
            else:
                self.assertFalse(registry_log.exists(), "a skipped or rejected run accessed Docker")

    @staticmethod
    def mock_env(root, commands, **overrides):
        for cmd, script in commands.items():
            executable = root / cmd
            executable.write_text("#!/bin/bash\nset -eu\n" + script + "\n")
            executable.chmod(0o700)
        env = dict(PATH=f"{root}:{os.environ['PATH']}", GITHUB_SHA=SHA, GITHUB_RUN_ID="34",
                   GITHUB_SERVER_URL="https://gitea.kenton.wang", GITHUB_REPOSITORY="Rinto/pmo_example",
                   GITHUB_OUTPUT=str(root / "outputs"), MOCK_HEAD=SHA, MOCK_TIP=SHA,
                   MOCK_DIGEST=DIGEST, MOCK_PUSH_FAIL="false", REGISTRY_LOG=str(root / "registry.log"),
                   REGISTRY_USER="test", REGISTRY_TOKEN="test")
        env.update(overrides)
        return env

    @staticmethod
    def run_script(script, root, env):
        return subprocess.run(["bash", str(script)], cwd=root, env=env, text=True,
                              capture_output=True, timeout=15)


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
