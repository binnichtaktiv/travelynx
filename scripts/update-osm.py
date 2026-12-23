#!/usr/bin/env python3
"""Refresh the host's read-only railway graph at most every three calendar months.

Run manually or from a daily systemd timer. No application database access or
Docker socket mount inside the app is needed.
"""
# SPDX-License-Identifier: AGPL-3.0-or-later
import argparse
import calendar
from contextlib import closing
import datetime as dt
import fcntl
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import urllib.parse
import urllib.request

UTC = dt.timezone.utc
GIB = 1024 ** 3
DEFAULT_URL = "https://download.geofabrik.de/europe/germany-latest.osm.pbf"
RETRY = dt.timedelta(days=7)


def add_three_months(value):
    month = value.month + 2
    year = value.year + month // 12
    month = month % 12 + 1
    return value.replace(year=year, month=month,
                         day=min(value.day, calendar.monthrange(year, month)[1]))


def metadata(path):
    if not path.exists():
        return {}
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        if db.execute("SELECT 1 FROM sqlite_master WHERE name='metadata'").fetchone():
            return dict(db.execute("SELECT key,value FROM metadata"))
    return {}


def imported_at(path, info):
    if not path.exists():
        return None
    if info.get("imported_utc"):
        try:
            return dt.datetime.fromisoformat(info["imported_utc"].replace("Z", "+00:00")).astimezone(UTC)
        except ValueError:
            pass
    return dt.datetime.fromtimestamp(path.stat().st_mtime, UTC)


def last_attempt(path):
    try:
        return dt.datetime.fromisoformat(path.read_text().strip()).astimezone(UTC)
    except FileNotFoundError:
        return None
    except ValueError:
        # An interrupted or manually edited stamp must not block all future updates.
        return dt.datetime.fromtimestamp(path.stat().st_mtime, UTC)


def due_at(last_import, attempt):
    due = add_three_months(last_import) if last_import else dt.datetime.min.replace(tzinfo=UTC)
    return max(due, attempt + RETRY) if attempt and (not last_import or attempt > last_import) else due


def download(url, target, reserve):
    # Check disk availability throughout the transfer, even when the
    # upstream server does not send Content-Length.
    with urllib.request.urlopen(url, timeout=60) as response:
        if urllib.parse.urlsplit(response.geturl()).scheme != "https":
            raise ValueError("OSM download redirected to a non-HTTPS URL")
        length = response.headers.get("Content-Length")
        if length and int(length) + reserve > shutil.disk_usage(target.parent).free:
            raise OSError("Insufficient disk space for OSM download and import")
        with target.open("xb") as out:
            while chunk := response.read(4 * 1024 * 1024):
                if shutil.disk_usage(target.parent).free < reserve + len(chunk):
                    raise OSError("OSM download stopped: disk space reserve reached")
                out.write(chunk)
        if length and target.stat().st_size != int(length):
            raise OSError("Incomplete OSM download")
        if not target.stat().st_size:
            raise OSError("Empty OSM download")


def check_image(image):
    # Never fetch or rebuild a missing application image automatically.
    subprocess.run(["docker", "image", "inspect", image],
                   stdout=subprocess.DEVNULL, check=True)


def import_graph(stage, source, image):
    name = "travelynx-osm-import-" + stage.name.removeprefix(".rail-update-")
    process = subprocess.Popen([
        "docker", "run", "--rm", "--name", name, "--pull=never", "--network=none", "--memory=2g", "--memory-swap=2g", "--cpus=1.5",
        "--user", f"{os.getuid()}:{os.getgid()}",
        "--mount", f"type=bind,src={stage},dst=/osm",
        "--entrypoint", "python3", image, "-u",
        "/app/scripts/osm-rail-router.py", "import",
        f"/osm/{source.name}", "/osm/rail.sqlite",
    ])
    try:
        while True:
            if shutil.disk_usage(stage).free < GIB:
                raise OSError("OSM import stopped: disk space reserve reached")
            try:
                status = process.wait(timeout=2)
                if status:
                    raise subprocess.CalledProcessError(status, process.args)
                return
            except subprocess.TimeoutExpired:
                continue
    except BaseException:
        # Killing the client alone does not reliably stop an import container.
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        try:
            subprocess.run(["docker", "rm", "-f", name], timeout=30,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except (OSError, subprocess.TimeoutExpired):
            pass
        raise


def validate_graph(path, source_name, old_info, allow_source_change):
    if not path.is_file():
        raise ValueError("Import did not produce rail.sqlite")
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        if db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise ValueError("SQLite integrity check failed")
        if db.execute("PRAGMA journal_mode").fetchone()[0] != "delete":
            raise ValueError("New graph is not a finalized standalone SQLite database")
        nodes = db.execute("SELECT count(*) FROM nodes").fetchone()[0]
        edges = db.execute("SELECT count(*) FROM edges").fetchone()[0]
        spatial = db.execute("SELECT count(*) FROM node_spatial").fetchone()[0]
        indexes = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='index'")}
        if not nodes or not edges or spatial != nodes or not {"edges_src", "edges_factor"} <= indexes:
            raise ValueError("Graph is empty or missing routing indexes")
        info = dict(db.execute("SELECT key,value FROM metadata"))
        if (info.get("source_file") != source_name or int(info.get("nodes", 0)) != nodes
                or int(info.get("edges", 0)) != edges):
            raise ValueError("Graph metadata does not match the import")
        # A markedly smaller extract is usually a wrong region or bad input.
        if not allow_source_change:
            for name, count in (("nodes", nodes), ("edges", edges)):
                if old_info.get(name) and count < 0.75 * int(old_info[name]):
                    raise ValueError(f"New graph has unexpectedly fewer {name}; keeping existing graph")
    return nodes, edges


def fingerprint(path):
    try:
        st = path.stat()
        return st.st_ino, st.st_size, st.st_mtime_ns
    except FileNotFoundError:
        return None


def update(args, now=None):
    now = now or dt.datetime.now(UTC)
    directory = Path(args.directory).resolve()
    target = directory / "rail.sqlite"
    attempt_file = directory / ".rail-update-attempt"
    source_name = Path(urllib.parse.urlsplit(args.url).path).name
    if urllib.parse.urlsplit(args.url).scheme != "https" or not source_name.endswith(".osm.pbf"):
        raise ValueError("Specify an HTTPS URL ending in .osm.pbf")
    if not directory.is_dir():
        raise ValueError(f"OSM directory not found: {directory}")

    def check_due():
        try:
            info = metadata(target)
        except sqlite3.DatabaseError:
            if not (getattr(args, "repair_invalid_graph", False) and args.force and not args.status):
                raise
            print("Existing SQLite graph is invalid; replacement explicitly authorized", flush=True)
            info = {}
        last = imported_at(target, info)
        due = due_at(last, last_attempt(attempt_file))
        print(f"Current graph: {info.get('source_file', 'unknown')}; imported: {last}; next eligible: {due}", flush=True)
        return info, due

    if args.status:
        check_due()
        return

    with (directory / ".rail-update.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("OSM update already running", flush=True)
            return
        old_info, due = check_due()
        if not args.force and now < due:
            print("OSM update not due", flush=True)
            return
        if (old_info.get("source_file") and old_info["source_file"] != source_name
                and not args.allow_source_change):
            raise ValueError("Source differs from existing graph. Select the same region or explicitly allow a source change.")
        # Runtime graph is read-only. Never replace a database with live
        # SQLite sidecars from an unrelated/manual write operation.
        def ensure_no_sidecars():
            if any(Path(str(target) + suffix).exists() for suffix in ("-wal", "-shm", "-journal")):
                raise ValueError("Existing graph has SQLite sidecars; stop other writers first")
        ensure_no_sidecars()
        old_fingerprint = fingerprint(target)
        reserve = max(3 * GIB, 4 * (target.stat().st_size if target.exists() else 0))
        if shutil.disk_usage(directory).free <= reserve:
            raise OSError("Insufficient space for OSM import")
        check_image(args.image)
        # Throttle failed attempts as well, so an unavailable/malformed
        # remote extract does not cause a full download each night.
        tmp_attempt = directory / ".rail-update-attempt.tmp"
        tmp_attempt.write_text(now.isoformat() + "\n")
        os.replace(tmp_attempt, attempt_file)
        with tempfile.TemporaryDirectory(prefix=".rail-update-", dir=directory) as work:
            stage = Path(work)
            source = stage / source_name
            print(f"Downloading {args.url}", flush=True)
            download(args.url, source, reserve)
            if shutil.disk_usage(stage).free < reserve:
                raise OSError("Insufficient disk space after OSM download")
            import_graph(stage, source, args.image)
            if shutil.disk_usage(stage).free < GIB:
                raise OSError("Insufficient disk space to publish OSM graph")
            new = stage / "rail.sqlite"
            nodes, edges = validate_graph(new, source_name, old_info, args.allow_source_change)
            ensure_no_sidecars()
            if fingerprint(target) != old_fingerprint:
                raise ValueError("Current graph changed during import; not overwriting it")
            # Same filesystem, atomic publication. In-flight read-only
            # routers retain the old open file; future routers open the new.
            with new.open("rb") as graph_file:
                os.fsync(graph_file.fileno())
            os.replace(new, target)
            dir_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)
            print(f"OSM graph updated: {nodes} nodes, {edges} edges", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", required=True, help="host directory mounted as /var/lib/travelynx/osm")
    parser.add_argument("--image", default="travelynx-local:2.22.11")
    parser.add_argument("--url", default=DEFAULT_URL)
    parser.add_argument("--status", action="store_true", help="show current import and next eligible update without changes")
    parser.add_argument("--force", action="store_true", help="refresh now instead of waiting three months")
    parser.add_argument("--allow-source-change", action="store_true", help="explicitly approve replacing the current region")
    parser.add_argument("--repair-invalid-graph", action="store_true",
                        help="allow replacement of unreadable SQLite graph (requires --force)")
    args = parser.parse_args()
    if args.repair_invalid_graph and (not args.force or args.status):
        parser.error("--repair-invalid-graph requires --force and cannot be used with --status")
    try:
        update(args)
    except (OSError, ValueError, sqlite3.Error, subprocess.CalledProcessError) as error:
        parser.exit(1, f"OSM update failed: {error}\n")


if __name__ == "__main__":
    main()
