#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# One-shot security audit from the host Compose directory. No live mounts,
# secrets or database access; neither scanner needs the Docker socket.
set -eu

if [ "$#" -ne 0 ]; then
    echo "Usage (from the Compose directory): sh path/to/scripts/audit-runtime.sh" >&2
    exit 2
fi

app=$(docker inspect --format '{{.Image}}' "$(docker compose ps -q web)")
db=$(docker inspect --format '{{.Image}}' "$(docker compose ps -q db)")
work=$(mktemp -d "$PWD/.travelynx-audit.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Check the actual running image IDs, not possibly newer tags.
printf 'Application image: %s\nPostgreSQL image: %s\n' "$app" "$db"

echo "=== Installed runtime Perl versions ==="
docker run --rm --network none --entrypoint perl "$app" /app/scripts/check-dependencies.pl

echo "=== Linked libxml2 version ==="
docker run --rm --network none --entrypoint perl "$app" -MXML::LibXML -e '
    print "libxml2 compiled: ", XML::LibXML::LIBXML_DOTTED_VERSION(), "\n";
    print "libxml2 runtime: ", XML::LibXML::LIBXML_RUNTIME_VERSION(), "\n";
'

echo "=== Installed Perl distribution inventory (before installing scanner) ==="
docker run --rm --network none --entrypoint perl "$app" -MExtUtils::Installed -e '
    my $installed = ExtUtils::Installed->new;
    for my $module (sort $installed->modules) {
        my $version = eval { $installed->version($module) };
        print "$module\t", defined($version) ? $version : "unknown", "\n";
    }
'

echo "=== CPAN advisory audit (temporary container) ==="
# Install the scanner into an isolated local library; never replace the
# application's Perl modules. The scanner's own installed modules may
# appear in the report. Its database ships with the CPAN::Audit release.
docker run --rm --user 0:0 --cpus 1.5 --memory 2g --entrypoint sh "$app" -ec '
    apt-get update >&2
    apt-get install -y --no-install-recommends cpanminus make gcc libc6-dev zlib1g-dev >&2
    perl "$(command -v cpanm)" --mirror https://cpan.metacpan.org/ --mirror-only \
        --local-lib-contained /tmp/tlx-audit --notest --verbose CPAN::Audit >&2
    export PERL5LIB=/tmp/tlx-audit/lib/perl5
    export CPAN_AUDIT_FRESH_DAYS=7
    perl /tmp/tlx-audit/bin/cpan-audit --version
    rc=0
    perl /tmp/tlx-audit/bin/cpan-audit installed --fresh --perl --no-color --json || rc=$?
    # 65..126 means findings, not a broken scan. Other nonzero codes
    # are errors and must not be reported as a successful audit.
    if [ "$rc" -ne 0 ] && { [ "$rc" -lt 65 ] || [ "$rc" -gt 126 ]; }; then
        exit "$rc"
    fi
'

# Trivy's vulnerability scan is separate from the CPAN advisory database.
# Use an explicit scanner release; download the current vulnerability DB.
# Reuse one temporary image archive and cache to bound host disk usage.
for service in web db; do
    if [ "$service" = web ]; then image=$app; else image=$db; fi
    printf '\n=== Container scan: %s (%s) ===\n' "$service" "$image"
    docker image save -o "$work/image.tar" "$image"
    docker run --rm --cpus 1.5 --memory 2g \
        --user "$(id -u):$(id -g)" --env HOME=/scan \
        --mount "type=bind,src=$work,dst=/scan" \
        aquasec/trivy:0.77.0 image --cache-dir /scan/cache \
        --scanners vuln --input /scan/image.tar --format table
    rm -f -- "$work/image.tar"
done
