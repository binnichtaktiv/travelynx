#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# Accept only explicit, existing test files beneath t/. Never pass prove
# options or arbitrary paths through to the container.
tests=
for file do
    case "$file" in
        t/*.t) ;;
        *) echo "Usage: run-integration-tests.sh [t/name.t ...]" >&2; exit 2 ;;
    esac
    name=${file#t/}
    case "$name" in
        *[!A-Za-z0-9_.-]*) echo "Invalid test file: $file" >&2; exit 2 ;;
    esac
    if [ ! -f "$root/$file" ]; then
        echo "Test file not found: $file" >&2
        exit 2
    fi
    tests="${tests}${tests:+ }$file"
done
# Explicit path, unique project, no deployment .env or Compose override.
tmp=$(mktemp -d)
project=travelynx-test-$(basename "$tmp" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')
compose() {
    docker compose --env-file /dev/null --project-directory "$root" \
        --project-name "$project" -f "$root/examples/docker/compose-test.yml" "$@"
}
cleanup() {
    status=$?
    trap - EXIT HUP INT TERM
    if ! compose down --volumes --remove-orphans; then
        echo "Test cleanup failed. Isolated project: $project" >&2
        status=1
    fi
    rmdir "$tmp"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
echo "Isolated test project: $project"
compose up -d --wait --wait-timeout 90 postgres
if [ -n "$tests" ]; then
    compose run --rm --no-deps -e "TRAVELYNX_TEST_FILES=$tests" tests
else
    compose run --rm --no-deps tests
fi
