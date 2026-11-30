#!/usr/bin/env python3
"""Start a PMO development snapshot and publish its verified task binding."""

import argparse
import fcntl
from http.client import HTTPConnection, HTTPException
import json
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess
import sys
import tempfile

DEV = Path(__file__).resolve().parent
ROOT = DEV.parent.parent
OWNER_LABEL = "io.rinto.pmo.dev-backend"
ROLE = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_-]*")
INSTANCE = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,57}[a-z0-9])?")
PROJECT = re.compile(r"pmo-be-[a-z0-9][a-z0-9_-]*")
CONTAINER_ID = re.compile(r"[0-9a-f]{64}")


def output(*command):
    return subprocess.check_output(command, text=True).strip()


def require_private_dir(path):
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError(f"Use a task directory owned by you with mode 0700: {path}")


def read_json(path, missing=None):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return missing
    with os.fdopen(fd) as file:
        info = os.fstat(file.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError(f"Not a private file: {path}")
        return json.load(file)


def write_json(path, value):
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as file:
        temp = Path(file.name)
        try:
            json.dump(value, file)
            file.write("\n")
            file.close()
            temp.replace(path)
        finally:
            temp.unlink(missing_ok=True)


def compose(state, *args, sha="0" * 40, capture=False):
    env = {k: v for k, v in os.environ.items() if not k.startswith(("COMPOSE_", "PMO_DEV_"))}
    env.update(
        PMO_DEV_OWNER=state["owner"], PMO_DEV_IMAGE=image_name(state, sha),
        PMO_DEV_INSTANCE=state["instance"], PMO_DEV_SHA=sha,
        PMO_DEV_TOKEN=state["token"], PMO_DEV_DB_PASSWORD=state["password"],
    )
    command = ["docker", "compose", "-p", state["project"], "-f", str(DEV / "compose.dev.yaml"),
               "--env-file", "/dev/null", *args]
    result = subprocess.run(command, env=env, check=True, text=True,
                            stdout=subprocess.PIPE if capture else None)
    return result.stdout.strip() if capture else None


def image_name(state, sha):
    return f"pmo-dev-{state['project']}:{sha}"


def check_ownership(state, require_empty=False):
    """Never let Compose adopt, modify or delete another launcher’s resources."""
    project, owner = state["project"], state["owner"]
    for command, named_resources in (
        (("ps", "-aq"), ()),
        (("network", "ls", "-q"), ("pairing", "private")),
        (("volume", "ls", "-q"), ("data", "pgdata")),
    ):
        base = ("docker", *command)
        project_label = ("--filter", f"label=com.docker.compose.project={project}")
        found = set(output(*base, *project_label).splitlines())
        owned = set(output(*base, "--filter", f"label={OWNER_LABEL}={owner}").splitlines())
        for name in named_resources:
            found.update(output(*base, "--filter", f"name=^{project}_{name}$").splitlines())
        if found - owned:
            raise ValueError(f"Compose project {project} has resources not owned by this task")
        if require_empty and found:
            raise ValueError(f"Compose project {project} still has resources; detach consumers and rerun down")


def build(state, sha):
    # Only the selected commit's allowed source paths enter the build context.
    with tempfile.TemporaryDirectory(prefix="pmo-dev-src-") as tmp:
        context = Path(tmp) / "source"
        context.mkdir()
        archive = Path(tmp) / "source.tar"
        subprocess.run(["git", "-C", str(ROOT), "archive", "--output", str(archive), sha, "--",
                        ".formatter.exs", "mix.exs", "mix.lock", "VERSION", "apps", "config", "skills"], check=True)
        subprocess.run(["tar", "-xf", str(archive), "-C", str(context)], check=True)
        (context / ".dockerignore").write_text("**/.env*\n**/*.secret.exs\nconfig/cli.json\n", encoding="utf-8")
        subprocess.run(["docker", "build", "-f", str(DEV / "Dockerfile"), "-t", image_name(state, sha),
                        str(context)], check=True, stdout=sys.stderr)


def mapped_port(address):
    match = re.fullmatch(r"127\.0\.0\.1:([1-9][0-9]{0,4})", address)
    if not match or int(match[1]) > 65535:
        raise ValueError(f"Expected one IPv4 loopback port mapping, got {address!r}")
    return int(match[1])


def locked_tidewave_version(lock):
    # The target snapshot may be older than the checkout providing the proxy.
    versions = re.findall(r'^\s*"tidewave": \{:hex, :tidewave, "([^"]+)"', lock, flags=re.MULTILINE)
    if len(versions) != 1:
        raise ValueError("Expected one Hex Tidewave version in the selected snapshot's mix.lock")
    return versions[0]


def verify_identity(record, expected_version):
    # Test the actual mapped runtime, not merely a Docker label or open socket.
    code = '''%{"instance_id" => System.fetch_env!("RINTO_INSTANCE_ID"),
                "sha" => System.fetch_env!("RINTO_WORKTREE_SHA"),
                "hostname" => System.fetch_env!("HOSTNAME"),
                "tidewave" => to_string(Application.spec(:tidewave, :vsn))}'''
    request = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {
        "name": "project_eval", "arguments": {"code": code, "json": True}}}
    conn = HTTPConnection(record["host"], record["port"], timeout=30)
    try:
        conn.request("POST", "/tidewave/mcp", json.dumps(request), {"Content-Type": "application/json"})
        response = conn.getresponse()
        if response.status != 200:
            raise ValueError(f"Tidewave identity check returned HTTP {response.status}")
        validate_identity(json.loads(response.read(65536)), record, expected_version)
    finally:
        conn.close()


def validate_identity(reply, record, expected_version):
    try:
        result = reply["result"]
        content, = result["content"]
        identity = json.loads(content["text"])
    except (KeyError, TypeError, ValueError) as exc:
        raise ValueError("Unexpected Tidewave identity response") from exc
    expected = {"instance_id": record["instance_id"], "sha": record["sha"],
                "hostname": record["container_id"][:12], "tidewave": expected_version}
    if (reply.get("jsonrpc") != "2.0" or reply.get("id") != 1 or result.get("isError")
            or content.get("type") != "text" or not isinstance(identity, dict) or identity.get("success") is not True):
        raise ValueError("Unexpected Tidewave identity response")
    found = identity.get("result")
    if not isinstance(found, dict):
        raise ValueError("Unexpected Tidewave identity result")
    if found != expected:
        fields = sorted(key for key in expected.keys() | found.keys()
                        if key not in expected or expected[key] != found.get(key))
        raise ValueError(f"Tidewave runtime does not match the selected snapshot: {', '.join(fields)}")


def discover(state, sha, expected_version):
    container_id = compose(state, "ps", "-q", "api", sha=sha, capture=True)
    if not CONTAINER_ID.fullmatch(container_id):
        raise ValueError("Expected one running api container")
    port = mapped_port(compose(state, "port", "api", "4000", sha=sha, capture=True))
    project, instance = state["project"], state["instance"]
    record = {"project": project, "service": "api", "instance_id": instance, "sha": sha,
              "dirty": False, "container_id": container_id, "host": "127.0.0.1", "port": port,
              "pairing_network": f"{project}_pairing", "api_proxy_target": f"http://api-{instance}:4000"}
    container, = json.loads(output("docker", "inspect", "--type", "container", container_id))
    network = container["NetworkSettings"]["Networks"].get(record["pairing_network"], {})
    if (container["State"].get("Health", {}).get("Status") != "healthy"
            or container["NetworkSettings"]["Ports"].get("4000/tcp") != [
                {"HostIp": record["host"], "HostPort": str(port)}]
            or f"api-{instance}" not in (network.get("Aliases") or [])):
        raise ValueError("Backend container does not have the expected health, port or pairing alias")
    verify_identity(record, expected_version)
    return record


def read_bindings(path):
    bindings = read_json(path, {"roles": {}})
    if not isinstance(bindings, dict) or not isinstance(bindings.get("roles"), dict):
        raise ValueError(f"Invalid roles in {path}")
    return bindings


def update_binding(path, role, record):
    bindings = read_bindings(path)
    roles = bindings["roles"]
    if record is None:
        if role not in roles:
            return
        del roles[role]
    else:
        roles[role] = record
    write_json(path, bindings)


def up(args, bindings, state_path, state):
    if state is None:
        existing = read_bindings(bindings)["roles"]
        if args.role in existing:
            raise ValueError(f"Role {args.role} already has a binding not owned by this launcher")
        state = {"project": args.project, "instance": args.instance, "owner": secrets.token_hex(16),
                 "token": secrets.token_hex(24), "password": secrets.token_hex(24)}
    elif (state["project"], state["instance"]) != (args.project, args.instance):
        raise ValueError("This role owns another project or instance; use down before changing its identity")

    check_ownership(state)
    sha = output("git", "-C", str(ROOT), "rev-parse", "--verify", "--end-of-options", f"{args.ref}^{{commit}}")
    expected_version = locked_tidewave_version(output("git", "-C", str(ROOT), "show", f"{sha}:mix.lock"))
    build(state, sha)
    check_ownership(state)
    write_json(state_path, state)
    update_binding(bindings, args.role, None)
    # Do not recreate the database when replacing the API container.
    compose(state, "up", "-d", "--wait", "--wait-timeout", "120", "db", sha=sha)
    compose(state, "up", "-d", "--no-deps", "--force-recreate", "--wait", "--wait-timeout", "120", "api", sha=sha)
    record = discover(state, sha, expected_version)
    update_binding(bindings, args.role, record)
    print(json.dumps(record))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("up", "revoke", "down", "token"):
        sub = commands.add_parser(command)
        sub.add_argument("role")
        if command == "up":
            sub.add_argument("project")
            sub.add_argument("instance")
            sub.add_argument("ref")
    args = parser.parse_args()
    if not ROLE.fullmatch(args.role):
        parser.error("ROLE must contain only ASCII alphanumerics, dashes or underscores and start with an alphanumeric")
    if args.command == "up" and not (PROJECT.fullmatch(args.project) and INSTANCE.fullmatch(args.instance)):
        parser.error("Choose a pmo-be-* project and a lowercase DNS instance label of at most 59 characters")

    bindings = Path(os.environ.get("RINTO_DEV_BINDINGS", ""))
    if not bindings.is_absolute() or not bindings.name:
        parser.error("Set RINTO_DEV_BINDINGS to an absolute task-private file path")
    require_private_dir(bindings.parent)
    private = bindings.with_name(f".{bindings.name}.backend")
    private.mkdir(mode=0o700, exist_ok=True)
    require_private_dir(private)
    lock = os.open(private / "lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(lock, "r+") as file:
        fcntl.flock(file, fcntl.LOCK_EX)
        state_path = private / f"{args.role}.json"
        state = read_json(state_path)
        if args.command == "up":
            up(args, bindings, state_path, state)
        elif state is None:
            raise ValueError(f"Role {args.role} is not owned by this launcher")
        elif args.command == "token":
            print(state["token"])
        else:
            update_binding(bindings, args.role, None)
            if args.command == "down":
                check_ownership(state)
                compose(state, "down", "--volumes")
                check_ownership(state, require_empty=True)
                state_path.unlink()


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, HTTPException, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
