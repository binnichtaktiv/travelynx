#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Check for a new IRIS station package before starting the private Docker stack."""
import argparse
import fcntl
import hashlib
import json
import re
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import uuid
from decimal import Decimal
from pathlib import Path

DIST = "Travel-Status-DE-IRIS"
RELEASE_URL = f"https://fastapi.metacpan.org/v1/release/{DIST}"
APP_SERVICES = ("web", "worker", "osm-worker")
CPAN_HOSTS = {"cpan.metacpan.org", "www.cpan.org", "cpan.org"}
DOCKERFILE = Path(__file__).resolve().parents[1] / "examples/docker/iris-update.Dockerfile"
WEB_PROBE = (
    "from http.client import HTTPConnection; "
    "c = HTTPConnection('127.0.0.1', 8093, timeout=3); "
    "c.request('GET', '/offline.html'); "
    "r = c.getresponse(); r.read(); c.close(); "
    "raise SystemExit(0 if r.status == 200 else 1)"
)


def log(message):
    print(f"IRIS: {message}", flush=True)


def run(*args, capture=False, check=True):
    return subprocess.run(args, check=check, text=True,
                          stdout=subprocess.PIPE if capture else None,
                          stderr=subprocess.PIPE if capture else None)


def output(*args):
    return run(*args, capture=True).stdout.strip()


def version(value):
    # The IRIS distribution uses plain CPAN decimal versions (2.05, 2.06,
    # ...). Refuse unknown formats instead of guessing upgrade order.
    text = str(value)
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)?", text):
        raise ValueError(f"unsupported release version: {text!r}")
    return Decimal(text)


def trusted_url(url, hosts):
    parsed = urllib.parse.urlsplit(url)
    return (parsed.scheme == "https" and parsed.hostname in hosts
            and parsed.username is None and parsed.password is None
            and parsed.port in (None, 443))


def fetch(url, hosts, max_bytes):
    if not trusted_url(url, hosts):
        raise ValueError("untrusted download URL")
    request = urllib.request.Request(url, headers={"User-Agent": "travelynx-iris-update/1"})
    with urllib.request.urlopen(request, timeout=10) as response:
        if not trusted_url(response.geturl(), hosts):
            raise ValueError("untrusted download redirect")
        data = response.read(max_bytes + 1)
    if len(data) > max_bytes:
        raise ValueError("download exceeds size limit")
    return data


def latest_release():
    release = json.loads(fetch(RELEASE_URL, {"fastapi.metacpan.org"}, 2 * 1024**2))
    if (release.get("distribution") != DIST
            or release.get("status") != "latest"
            or release.get("maturity") != "released"
            or release.get("authorized") is not True):
        raise ValueError("metadata is not an authorized stable IRIS release")
    version(release["version"])
    url = release["download_url"]
    if not trusted_url(url, CPAN_HOSTS):
        raise ValueError("untrusted CPAN archive URL")
    if not urllib.parse.urlsplit(url).path.startswith("/authors/id/"):
        raise ValueError("unexpected archive path")
    checksum = release["checksum_sha256"]
    if not re.fullmatch(r"[a-fA-F0-9]{64}", checksum):
        raise ValueError("missing release SHA-256")
    return release


def archive(release):
    data = fetch(release["download_url"], CPAN_HOSTS, 20 * 1024**2)
    if hashlib.sha256(data).hexdigest() != release["checksum_sha256"].lower():
        raise ValueError("CPAN archive checksum mismatch")
    return data


def configured_image():
    config = json.loads(output("docker", "compose", "config", "--format", "json"))
    services = config["services"]
    images = {services[service]["image"] for service in APP_SERVICES}
    if len(images) != 1:
        raise ValueError("web and both workers must use the same image")
    image = images.pop()
    # Do not silently replace a registry image or an immutable digest.
    if not image.startswith("travelynx-local:") or "@" in image:
        raise ValueError("only a local travelynx-local:<tag> image is supported")
    return image


def image_id(image):
    return output("docker", "image", "inspect", "--format", "{{.Id}}", image)


def installed(image):
    raw = output(
        "docker", "run", "--rm", "--pull=never", "--network", "none", "--entrypoint", "perl", image,
        "-MTravel::Status::DE::IRIS", "-MTravel::Status::DE::IRIS::Stations", "-e",
        'print join("|", $Travel::Status::DE::IRIS::VERSION, '
        '$Travel::Status::DE::IRIS::Stations::VERSION, '
        'scalar Travel::Status::DE::IRIS::Stations::get_stations())',
    )
    module, stations, count = raw.split("|")
    if int(count) <= 0:
        raise ValueError("installed station table is empty")
    return version(module), version(stations), int(count)


def prepare_update(image, base_id, old, release):
    """Build/verify the candidate while the existing containers keep running."""
    suffix = uuid.uuid4().hex[:12]
    base = f"travelynx-iris-base:{suffix}"
    candidate = f"travelynx-iris-candidate:{suffix}"
    try:
        # Keep a stable local reference to the exact image inspected above.
        run("docker", "tag", base_id, base)
        user = output("docker", "image", "inspect", "--format", "{{.Config.User}}", base) or "0"
        with tempfile.TemporaryDirectory(prefix="travelynx-iris-") as directory:
            (Path(directory) / "iris.tar.gz").write_bytes(archive(release))
            (Path(directory) / "Dockerfile").write_bytes(DOCKERFILE.read_bytes())
            run("docker", "build", "--pull=false",
                "--build-arg", f"BASE_IMAGE={base}",
                "--build-arg", f"IRIS_RUNTIME_USER={user}",
                "-t", candidate, directory)

        candidate_user = output("docker", "image", "inspect",
                                "--format", "{{.Config.User}}", candidate) or "0"
        if candidate_user != user:
            raise ValueError("candidate runtime user differs from the original image")
        new = installed(candidate)
        if (max(new[:2]) != version(release["version"])
                or new[0] < old[0] or new[1] < old[1]
                or new[2] < old[2] * 0.9):
            raise ValueError("candidate IRIS version or station count failed validation")
        # New source images also have the complete direct-dependency check.
        # Older images can still receive IRIS updates without that script.
        run("docker", "run", "--rm", "--pull=never", "--network", "none",
            "--entrypoint", "sh", candidate, "-ec",
            "if [ -f /app/scripts/check-dependencies.pl ]; then "
            "exec perl /app/scripts/check-dependencies.pl; fi")
        if image_id(image) != base_id:
            raise ValueError("application image changed during update; retry at next startup")
        log(f"validated release {new[0]} (station data {new[1]}, {new[2]} stations)")
        return candidate
    except Exception:
        run("docker", "image", "rm", candidate, capture=True, check=False)
        raise
    finally:
        run("docker", "image", "rm", base, capture=True, check=False)


def check_update(image):
    try:
        base_id = image_id(image)
        old = installed(base_id)
        release = latest_release()
        target = version(release["version"])
        log(f"installed {old[0]} (station data {old[1]}), latest {target}")
        if target <= max(old[:2]):
            return None
        return prepare_update(image, base_id, old, release), base_id
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        # An inaccessible mirror or incompatible package must not replace the
        # application image or prevent starting an otherwise working stack.
        log(f"update skipped ({error}); retaining existing image")
        return None


def deployed_image_differs(image):
    """Stop old workers before a source-image update, not only IRIS updates."""
    intended = image_id(image)
    for service in APP_SERVICES:
        ids = output("docker", "compose", "ps", "-a", "-q", service).splitlines()
        for container in ids:
            deployed = output("docker", "inspect", "--format", "{{.Image}}", container)
            if deployed != intended:
                return True
    return False


def wait_for_web():
    # Keep supporting deployments without the optional Compose healthcheck.
    # This HTTP probe also checks that the web server handles requests, rather
    # than merely accepting TCP connections.
    deadline = time.monotonic() + 300
    while time.monotonic() < deadline:
        result = run("docker", "compose", "exec", "-T", "web",
                     "python3", "-c", WEB_PROBE, capture=True, check=False)
        if result.returncode == 0:
            return
        time.sleep(2)
    raise RuntimeError("web did not become ready; workers not started")


def start_stack(image, update):
    # Start/wait for the existing database without recreating it, including
    # when a newer postgres:16 image is already present locally.
    candidate = update[0] if update else None
    try:
        run("docker", "compose", "up", "-d", "--no-build", "--no-recreate",
            "--wait", "--wait-timeout", "90", "db")
    except subprocess.SubprocessError:
        if candidate:
            run("docker", "image", "rm", candidate, capture=True, check=False)
        raise
    workers_stopped = False
    if update:
        candidate, base_id = update
        try:
            if image_id(image) != base_id:
                log("application image changed; discarding candidate")
            else:
                # The DB is never stopped or recreated by the update. Stop the
                # old workers before the new web process migrates station data.
                run("docker", "tag", base_id, image + "-iris-previous")
                run("docker", "compose", "stop", "worker", "osm-worker")
                workers_stopped = True
                try:
                    run("docker", "tag", candidate, image)
                except subprocess.SubprocessError:
                    # No migration has run, so restoring the existing worker
                    # services is safe. Never roll back automatically afterward.
                    run("docker", "compose", "up", "-d", "--no-build",
                        "--no-deps", "worker", "osm-worker")
                    raise
                log("updated image installed; synchronizing via normal web startup")
        finally:
            run("docker", "image", "rm", candidate, capture=True, check=False)
    if not workers_stopped and deployed_image_differs(image):
        log("application image changed; stopping old workers before web startup")
        run("docker", "compose", "stop", "worker", "osm-worker")
    run("docker", "compose", "up", "-d", "--no-build", "--no-deps",
        "--wait", "--wait-timeout", "420", "web")
    wait_for_web()
    run("docker", "compose", "up", "-d", "--no-build", "--no-deps", "worker", "osm-worker")
    log("stack ready")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-only", action="store_true",
                        help="report package versions without building, tagging or starting anything")
    args = parser.parse_args()
    # Run from the deployment directory containing docker-compose.yml.
    if not Path("docker-compose.yml").is_file() and not Path("compose.yaml").is_file():
        parser.error("run from the Docker Compose deployment directory")
    with open(".iris-update.lock", "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            log("another update is already running")
            return 0
        try:
            image = configured_image()
            if args.check_only:
                old = installed(image)
                remote = latest_release()
                log(f"installed {old[0]} (station data {old[1]}), latest {version(remote['version'])}")
                return 0
            start_stack(image, check_update(image))
            return 0
        except (OSError, ValueError, KeyError, TypeError, RuntimeError,
                subprocess.SubprocessError) as error:
            log(f"startup/check failed: {error}")
            return 1


if __name__ == "__main__":
    sys.exit(main())
