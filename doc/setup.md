# Hosting your own travelynx

This document describes how to host your own travelynx instance.

## Assumptions

Parts of this documentation make the following assumptions

* The travelynx web service and associated commands will be run by the UNIX user `travelynx`, which you have already set up.
* You have a git clone of https://git.finalrewind.org/derf/travelynx.git in a suitable directory, e.g. `/srv/www/travelynx`.
* The git clone is readable by the `travelynx` user (this applies to both `.git` and all checked-out files).

Unless noted otherwise, all of the following commands are run as the `travelynx` user.

## Dependencies

On Debian 13 (trixie), the following packages are required:

 * perl ≥ 5.40
 * carton (Perl package manager)
 * build-essential (C/C++ compiler and build utilities)
 * git
 * libdb5.3-dev
 * libpq-dev
 * libssl-dev
 * libxml2-dev
 * zlib1g-dev

## Installation

travelynx depends on a set of Perl modules which are documented in `cpanfile`.
After installing the dependencies mentioned above, you can use **carton** to install Perl dependencies locally.
You may alsobe able to use cpanminus; however, this method is untested.

In the project root directory (where `cpanfile` resides, e.g., `/srv/www/travelynx`), run

```
carton install --deployment
```

Afterwards, either set `PERL5LIB=/srv/www/travelynx/local/lib/perl5` (or similar) before executing any travelynx commands (see configs in the examples directory), or wrap them with `carton exec`, e.g. `carton exec hypnotoad index.pl`

## Setup

### Database

First, you need to set up a PostgreSQL database so that travelynx can store user accounts and journeys.
It must be at least version 9.4 and must use a UTF-8 locale.
The following steps describe setup on a Debian 9 system; setup on other distributions should be similar.

* Write down a strong random password
* Create a postgres user for travelynx: `sudo -u postgres createuser -P travelynx` (enter password when prompted)
* Create the database: `sudo -u postgres createdb -O travelynx travelynx`
* Copy `examples/travelynx.conf` to the git repository's root directory (the one in which `index.pl` resides, e.g., `/srv/www/travelynx`), and edit it.
* Make sure to configure db, cache, mail, and secrets.
* Initialize the database: `carton exec perl index.pl database migrate`

### Mail

In case you plan to operate a travelynx instance that allows anyone to register an account, your server also needs to be able to send mail.
Set up your MTA of choice and make sure that the sendmail binary can be used for outgoing mails.
Mail reception on the server is not required.

### Web Service

Finally, configure the web service:

* Set up a travelynx service using the service supervisor of your choice
  (see `examples/travelynx.service` for a systemd unit file)
* Account exports are generated on demand. No writable public export directory is required.
  Remove obsolete export files from `public/tmp` after upgrading; do not serve this directory through a reverse proxy.
* create `templates/imprint.html.ep` and enter imprint as well as privacy policy data.
* create `templates/terms-of-service.html.ep` and enter your terms of service.
* Configure your web server to reverse-provy requests to the travelynx web service.
  See `examples/nginx-site` for an appropriate nginx config snippet.
* Install a `timeout 5m carton exec perl index.pl work -m production` cronjob.
  It is used to update realtime data and perform automatic checkout and should run every three minutes or so, see `examples/cron`.

You can now start the travelynx service, navigate to the website and register your first account.
There is no admin account; all management is performed via cron or (in non-standard cases) on the command line.

Please open an issue on <https://github.com/derf/travelynx/issues> or send a mail to derf+travelynx@finalrewind.org if there is anything missing or ambiguous in this setup manual.

Note that Deutsche Bahn have put parts of their API behind an IP reputation filter.
In general, checkins with the bahn.de backend will only be possible if travelynx is accessing it from a residential (non-server) IP range.
See the dbris bahn.de proxy / proxies setting in `example/travelynx.conf` for workarounds.

## Updating

It is recommended to run travelynx directly from the git repository.  This way,
**examples/update.sh** will automatically perform a git pull and apply any
required database migrations. For releases that bump dependency versions or
introduce new dependencies, run **examples/update.sh with-deps**.

If you are not using carton, or have some other peculiarities in your setup,
you may need to adjust the script.

## Setup with Docker (EXPERIMENTAL)
---

Note that travelynx Docker support is experimental and, in its current form,
far from best practices. Pull requests are appreciated.

First, you need to set up a PostgreSQL database so that travelynx can store
user accounts and journeys. It must be at least version 9.4 and must use a
UTF-8 locale. See above (or `examples/docker/postgres-init.sh`) for database
initialization. You do not need to perform the `database migrate` step.

Prepare the travelynx configuration and the email transport script as
regular files. Optional instance-specific imprint/privacy-policy and terms
templates can be placed in the same `local/` directory. Supply the actual
instance-specific content if offering public registration; the container
does not invent legal text.

* `mkdir local`
* copy examples/travelynx.conf to local/travelynx.conf and configure it.
* copy examples/docker/email-transport.sh to local/email-transport.sh and configure it.
  The travelynx container does not contain a mail server, so it needs a
  separate SMTP server to send mail. It does not receive mail.
* If applicable, create local/imprint.html.ep with your imprint and privacy policy.
* If applicable, create local/terms-of-service.html.ep with your terms of service.
  Do not replace `templates/privacy.html.ep`: it is the authenticated account
  privacy-settings form, not the privacy policy. Missing optional pages return
  404 and their footer/login links are hidden. The older /app/local mount
  remains supported.
* Configure your web server to reverse-provy requests to the travelynx
  instance. See `examples/nginx-site` for an nginx config.

travelynx consists of two runtimes: the web application and a background
worker. Your service supervisor (or docker compose / docker stack / kubernetes
setup) should orchestrate them somewhere along these lines.

* `docker pull derfnull/travelynx:latest`
* Start web application: `docker run -p 8093:8093 -v ${PWD}/local:/local:ro travelynx:latest`
* Wait until localhost:8093 responds to requests
* Start worker: `docker run -v ${PWD}/local:/local:ro travelynx:latest worker`

To install an update: stop worker and web application, update the travelynx
image, and start them again. Database migrations will be performed
automatically. Note that downgrades are not supported.

## Optional Compose hardening for the private stack

For the four-service installation (`db`, `web`, `worker` and
`osm-worker`), `examples/docker/compose-hardening.yml` extends the existing
Compose file. It contains no credentials and changes neither volumes nor
ports, image tags or the PostgreSQL version. Copy it into the deployment
directory as `docker-compose.override.yml` if no Compose override already
exists:

```sh
cd ~/docker/travelynx
cp -n dockerBuild/travelynx/examples/docker/compose-hardening.yml docker-compose.override.yml
docker compose config --quiet
```

The health check requests the existing static offline page locally inside
the web container. Compose starts new workers only after the web server
has completed its database migration and returns HTTP 200. PostgreSQL
retains its existing health check. The IRIS startup script also waits for
a healthy web service; when the application image changes, it stops the
old workers before starting the web service, even if no IRIS update is needed.

All four containers use Docker's rotating `local` logging driver with
three files of approximately 10 MB each. The three application containers
cannot acquire additional privileges when executing new programs
(`no-new-privileges`). This does not yet switch them to a non-root user.
Database permissions remain unchanged.

On first applying these changes, stop the application services, start the
database container with the new logging configuration and wait for it to
be healthy. The database container may be recreated once, but its persistent
data volume is retained:

```sh
docker compose stop worker osm-worker web
docker compose up -d --wait db
python3 dockerBuild/travelynx/scripts/start-with-iris-update.py
docker compose ps
```

No image build is required for these changes (the IRIS script may install
a new IRIS package as usual). Never use `docker compose down -v` for this
operation. A Docker restart alone (e.g. after a host reboot) does not
reapply Compose's `depends_on`; the existing Docker restart policy remains
in effect for service recovery. An `unhealthy` status reports a problem
but does not automatically restart the container.

The tests in `python3 t/docker-deployment-test.py` check the HTTP probe
and, if a Compose CLI is available, the actual merged configuration using
a test fixture without production data. They do not start containers.

## Bind mounts for the private Docker installation

Individual configuration files must be regular files, not directories.
Otherwise, the short Compose bind syntax automatically creates a
directory when a source file is missing. The following volume anchor is
sufficient for the private stack; the rest of the existing Compose file
(image, services, ports, database volume and credentials) is unchanged:

```yaml
x-travelynx-volumes: &travelynx-volumes
  - type: bind
    source: ./travelynx.conf
    target: /local/travelynx.conf
    read_only: true
    bind:
      create_host_path: false
  - type: bind
    source: ./custom/email-transport.sh
    target: /local/email-transport.sh
    read_only: true
    bind:
      create_host_path: false
  - type: bind
    source: ./osm
    target: /var/lib/travelynx/osm
    read_only: true
    bind:
      create_host_path: false
```

The container also accepts the mail script at the legacy path
`/app/local/email-transport.sh`; a duplicate mount is no longer needed.
If no mail transport is configured, the file can be empty. Sending mail
still requires an appropriate SMTP configuration.

Add the optional imprint and terms-of-service mounts only if the
respective regular files exist (e.g. `./custom/imprint.html.ep` to
`/local/imprint.html.ep`, likewise for `terms-of-service.html.ep`).
Use `create_host_path: false` for these as well. Remove the old
`custom/privacy.html.ep` mount; the built-in privacy page belongs to
account settings. Existing empty directories can remain on the host.
Do not overwrite unrelated files.

After changes, run `docker compose config --quiet` and the
`check-docker-runtime.pl` check. If reverting to an older image, restore the
corresponding previous Compose file.

## Perl version and Docker image dependencies

The Docker build defaults to the stable Perl 5.44 series on Debian Trixie
(`perl:5.44-slim-trixie`). The `PERL_SERIES` build argument permits a
controlled switch, e.g. to 5.42. The application requires at least Perl 5.40.

Docker installs direct and transitive CPAN dependencies from `cpanfile`
using the runtime image's Perl interpreter and an HTTPS mirror.
The existing `cpanfile.snapshot` remains available for Carton-based
installations but is not used as a lockfile by the Docker build.
A fresh build can therefore include newer compatible module versions;
it is not bit-for-bit reproducible. Retain the previous working image
until the new build has been tested successfully.

The `dependencies` stage uses only `cpanfile` and the Perl base image as
project and image inputs respectively. Normal changes to application
code, templates or assets reuse installed dependencies when the build
cache is available. Changing the interpreter requires a one-time
reinstallation, including native Perl modules. Afterwards, `libpq-dev`
is removed along with other unnecessary development headers;
the runtime library `libpq5` remains installed.

During the build and for newer IRIS update candidates,
`scripts/check-dependencies.pl` runs as the actual runtime user to
verify that the modules listed in `cpanfile` can be loaded and satisfy
their minimum versions. The check requires neither network access nor a
database and writes no version file. Installed versions can be displayed
at any time:

```sh
cd ~/docker/travelynx
docker compose exec web perl scripts/check-dependencies.pl
```

Normal source builds continue to use the usual command
(`TRAVELYNX_UID/GID` as described in the next section):

```sh
docker build --build-arg travelynx_version=2.22.11 \
  --build-arg TRAVELYNX_UID="$(id -u)" \
  --build-arg TRAVELYNX_GID="$(id -g)" \
  -t travelynx-local:2.22.11 .
```

To explicitly refresh the Perl base image to its latest patch release
and update Debian and CPAN dependencies, add the BuildKit options
`--pull --no-cache-filter dependencies`. This is not necessary for
ordinary code changes. Older builders without stage filtering can use
`--no-cache` instead, which rebuilds all stages. The automatic IRIS
startup check is independent of this process and changes the existing
image only when a newer IRIS package is available.

## Running the application as a non-root user

New source images use the `travelynx` user (UID/GID 1000 by default).
The Docker build still installs dependencies as root, then switches users
and verifies that prepared assets remain accessible. Application code
remains root-owned; `/home/travelynx`, `/var/cache/travelynx` and the
usual `/tmp` are writable by the runtime user. PostgreSQL configuration
is unchanged. The IRIS update uses root only while building the derived
image and then verifies the original runtime user.

For the private stack, the build can use the host account's UID/GID so
owner-readable configuration files remain accessible. Run these commands
as the normal deployment user, not as root. First retain the running
image tag:

```sh
cd ~/docker/travelynx/dockerBuild/travelynx
docker tag travelynx-local:2.22.11 travelynx-local:2.22.11-before-nonroot
docker build --build-arg travelynx_version=2.22.11 \
  --build-arg TRAVELYNX_UID="$(id -u)" \
  --build-arg TRAVELYNX_GID="$(id -g)" \
  -t travelynx-local:2.22.11 .
```

The previous stack continues running unchanged during the build.
Before restarting, check the new image with the actual bind mounts in
short-lived containers:

```sh
cd ~/docker/travelynx
docker compose run --rm --no-deps --entrypoint perl web scripts/check-docker-runtime.pl
docker compose run --rm --no-deps --entrypoint perl osm-worker scripts/check-docker-runtime.pl --osm
```

Without migrating the database, the check verifies access to the
configuration, mail script, cache directories, PID directory and OSM
database. It writes and removes only its own temporary files and test
cache entries. No emails are sent.

If a check fails, restore the old tag before restarting and investigate
the reported permissions:

```sh
docker tag travelynx-local:2.22.11-before-nonroot travelynx-local:2.22.11
```

Cache paths must be writable by the runtime user. Typical values are
`/var/cache/travelynx/iris` and `/var/cache/travelynx/iris-rt`. For
`hypnotoad.pid_file`, use e.g. `/tmp/travelynx.pid`. Do not make blanket
permission changes to host files or the database volume. Bind mounts
can remain read-only. If host files have a different owner, check the
specific UID/GID and permissions; do not make credentials world-readable.

After successful checks, run the existing IRIS startup service (or
`scripts/start-with-iris-update.py` from the deployment directory). With
a new application image, the old workers are automatically stopped before
web startup. Then use `docker compose exec web id` and the equivalent
commands for both workers to verify that UID and GID are nonzero.
If necessary, restore the previous image tag and run the startup service
again, provided no incompatible database migration has taken place.

## Optional IRIS update at Docker stack startup

The IRIS station data is distributed with the CPAN package
`Travel::Status::DE::IRIS`. A regular container restart only compares the
installed version with the database. The optional host script checks
MetaCPAN before starting the stack for a newer authorized stable release.

Requirements: Python 3 on the host, Docker Compose with
`config --format json` and `up --wait`, the normal local Docker builder,
an already-built `travelynx-local:<tag>` image and the services
`db`, `web`, `worker` and `osm-worker`. All three travelynx services must
use the same local image tag. Run the script in the directory containing
the production Compose file, not in the Git checkout. Example:

```sh
cd ~/docker/travelynx
python3 dockerBuild/travelynx/scripts/start-with-iris-update.py --check-only
python3 dockerBuild/travelynx/scripts/start-with-iris-update.py
```

The first invocation only reports versions. The second starts the stack.
Only when a newer package exists does it download the archive, verify it
against the SHA-256 digest published by MetaCPAN, and install it in a derived
image. The Perl dependencies and tested application code from the base image
are not rebuilt in full. Required new package dependencies and temporary
build tools are installed from the package sources as in a normal build.
Candidate validation loads IRIS and its station data without network or
database access. If version checking, downloading or building fails,
the existing image remains active.

The two background workers are stopped only after successful candidate
validation. The existing database container is not recreated. Normal web
startup performs station synchronization; the workers then start when
the web service returns HTTP 200 (and is healthy if the Compose health
check is installed). The previous image is retained under the tag with
the suffix `-iris-previous`. Once a migration has begun, the database
is not automatically downgraded. Continue to maintain normal database backups.

For automatic server startup, the private installation uses the oneshot
service `/etc/systemd/system/travelynx-iris-update.service` after
`docker.service` and `network-online.target`. Example installation (adjust the user and paths for your host):

```ini
[Unit]
Description=Start travelynx and check for IRIS updates
After=docker.service network-online.target
Requires=docker.service
Wants=network-online.target

[Service]
Type=oneshot
User=railuser
WorkingDirectory=/home/railuser/docker/travelynx
ExecStart=/usr/bin/python3 /home/railuser/docker/travelynx/dockerBuild/travelynx/scripts/start-with-iris-update.py
TimeoutStartSec=30min

[Install]
WantedBy=multi-user.target
```

Only for a new installation, create this file and enable the service
for server startup:

```sh
sudo systemctl daemon-reload
sudo systemctl enable travelynx-iris-update.service
```

For a regular application update, update the Git checkout, build the
local image as usual and then invoke the existing startup service:

```sh
cd ~/docker/travelynx/dockerBuild/travelynx
docker build --build-arg travelynx_version=2.22.11 -t travelynx-local:2.22.11 .
cd ~/docker/travelynx
sudo systemctl start travelynx-iris-update.service
docker compose ps
```

A host script or documentation update alone, without changing the
application image, does not require this build. To inspect the service:

```sh
sudo systemctl cat travelynx-iris-update.service
sudo journalctl -u travelynx-iris-update.service -n 40 --no-pager
```

The host user running the script must have Docker access. Docker's
`restart: unless-stopped` can start the existing installation at boot;
the new shared image takes over only if the check finds an update.
The service does not require a Docker socket inside an application
container. For manual stack starts, use the host script instead of
a direct `docker compose up -d`; restarting a single Docker container
does not trigger the check. A later source build with an old dependency
cache can revert the IRIS version until the script runs again.

Offline tests: `python3 t/iris-update-test.py`. These tests use simulated
Docker and network calls and do not modify an installation.

## Local OSM railway graph for missing tracks

Travelynx can reconstruct missing tracks using a local OpenStreetMap
railway graph. The importer requires `python3-pyosmium` and `osmium-tool`.
Both packages are included in the supplied Dockerfile. It first filters
the PBF extract to railway ways and referenced nodes. Only this reduced
dataset is processed with PyOsmium. The node-location table uses a
disk-backed `sparse_file_array` instead of residing entirely in RAM.
SQLite batches further bound memory use; indexes are created after
importing. The finished database is activated atomically only after
successful validation.

The generated SQLite database resides in a persistent host directory.
The PBF archive and import files are needed only temporarily during
automatic updates. The web service and OSM worker need the
`TRAVELNYX_OSM_RAIL_DB` environment variable containing the SQLite path
and a read-only mount of the directory. Example for Docker Compose:

```yaml
environment:
  TRAVELNYX_OSM_RAIL_DB: /var/lib/travelynx/osm/rail.sqlite
volumes:
  - ./osm:/var/lib/travelynx/osm:ro
```

For a new installation with an already-built travelynx image, first
create the host directory. The same script used for regular updates
downloads the Germany extract, imports it and validates it. If a graph
already exists, the normal update interval applies:

```sh
cd ~/docker/travelynx
mkdir -p osm
python3 dockerBuild/travelynx/scripts/update-osm.py --directory "$PWD/osm"
```

Monitor the first complete Germany import under the automatic resource
limits using its progress messages (see the automatic update section).

**Alternative: offline import from an existing PBF file.** The direct
importer can still be started as a separate one-shot container. Do not
run it simultaneously with the automatic host updater: if a timer is
configured, first disable or stop it and let any running import finish.
Unlike the host script, the direct importer checks neither the
three-month interval nor the previous graph's source and size.
Adjust filenames and resource limits:

```sh
docker run --rm --name travelynx-osm-import \
  --memory=3g --cpus=2 \
  --user "$(id -u):$(id -g)" \
  --entrypoint python3 \
  -v "$PWD/osm:/var/lib/travelynx/osm:rw" \
  travelynx-local:2.22.11 \
  -u /app/scripts/osm-rail-router.py import \
  /var/lib/travelynx/osm/germany-latest.osm.pbf \
  /var/lib/travelynx/osm/rail.sqlite
```

The importer reports progress on stderr. When it runs in the background,
monitor it with `docker logs -f travelynx-osm-import` and stop it with
`docker stop travelynx-osm-import`. If interrupted, the previous
`rail.sqlite` is retained; incomplete temporary files are removed on the
next import. Re-enable any previously disabled timer after a manual import.

On first application startup with the current Docker image, the web
container migrates the PostgreSQL schema as usual. Later graph updates
require neither a migration nor a container restart. The missing-track
reconstruction action on the history page only processes the signed-in
account's journeys and skips those with stored polylines. Journeys
without coordinates for all intermediate stops or a connected OSM
railway path are left unchanged.

To test a route, pass JSON on stdin inside the existing container
(from the deployment directory):

```sh
printf '%s' '{"stops":[[51.2562,7.1508],[51.2194,7.0833]]}' | \
  docker compose exec -T osm-worker python3 /app/scripts/osm-rail-router.py route \
  /var/lib/travelynx/osm/rail.sqlite
```

Coordinates are `[latitude, longitude]`. The router connects the stops
through the imported railway graph and returns a polyline. It cannot
determine which of several parallel tracks a train actually used in the
past. The result is a plausible OSM reconstruction, not a historical
track recording. Missing stops, missing connections and excessive
snapping distances produce errors rather than straight-line fallback
tracks.

OpenStreetMap data is licensed under the ODbL. When publishing or
distributing derived data, ensure the required attribution and license
compliance. See https://www.openstreetmap.org/copyright.

### Historical migration note (schema 78)

Only when upgrading from a database schema older than 78: stop all
old web and worker containers and back up PostgreSQL before upgrading.
Migration 78 removes polylines previously stored as `source = 'osm'`
because they used the wrong coordinate order. Backend and uploaded
polylines are unchanged. Affected distance values and statistics caches
are reset. Run missing-track reconstruction again on the history page.
The SQLite railway graph does not need to be reimported. No repeat
cleanup is required for a current installation (schema 78 or newer).
Run only one OSM worker.

Offline router test: `python3 t/osm-router-test.py`.

### Updating the OSM railway graph automatically

The host script `scripts/update-osm.py` checks the import date in the
SQLite database and updates the graph after three calendar months.
A failed download or import is retried at the earliest after seven days.
It uses Geofabrik's Germany extract by default. If the existing database
originates from a differently named PBF file, automatic replacement is
refused. Choose the correct source with `--url`, or confirm an intended
source change once with `--allow-source-change --force`. The script
requires Python 3 on the host and an already-built travelynx Docker
image. It needs no additional persistent service or PostgreSQL access.

Example for the directory structure `~/docker/travelynx` and repository
`dockerBuild/travelynx`:

```sh
cd ~/docker/travelynx
python3 dockerBuild/travelynx/scripts/update-osm.py --directory "$PWD/osm" --status
```

The status displays the previously imported filename and the next
possible update time without starting a download.

The private installation uses two separate oneshot services and a timer:

| Unit | Purpose |
| --- | --- |
| `travelynx-iris-update.service` | Check the IRIS package and start the Docker stack |
| `travelynx-osm-update.service` | Check and update the railway graph if needed |
| `travelynx-osm-update.timer` | Run the OSM service daily at 06:15 |

The IRIS check at server startup is unchanged. The OSM service does not
restart the stack and is not separately enabled at boot. For an existing
installation, inspect it with `systemctl cat travelynx-osm-update.service`
and `systemctl list-timers travelynx-osm-update.timer`.

Only for a new installation, create the following two files under
`/etc/systemd/system/`. The user must have Docker access and write
permission for the host's `osm/` directory. Adjust the user, paths,
image tag, and download URL if using a different region.

`travelynx-osm-update.service`:

```ini
[Unit]
Description=Update the travelynx OSM railway graph
After=docker.service network-online.target
Requires=docker.service
Wants=network-online.target

[Service]
Type=oneshot
User=railuser
WorkingDirectory=/home/railuser/docker/travelynx
ExecStart=/usr/bin/python3 /home/railuser/docker/travelynx/dockerBuild/travelynx/scripts/update-osm.py --directory /home/railuser/docker/travelynx/osm
Nice=10
IOSchedulingClass=idle
TimeoutStartSec=12h
```

`travelynx-osm-update.timer`:

```ini
[Unit]
Description=Check for travelynx OSM graph updates

[Timer]
OnCalendar=*-*-* 06:15:00 Europe/Berlin
Persistent=true
Unit=travelynx-osm-update.service

[Install]
WantedBy=timers.target
```

Verify that the script exists and enable only the timer:

```sh
cd ~/docker/travelynx
if test -f dockerBuild/travelynx/scripts/update-osm.py; then
  sudo systemctl daemon-reload &&
  sudo systemctl enable --now travelynx-osm-update.timer &&
  systemctl list-timers travelynx-osm-update.timer
else
  echo "The OSM update script is missing; install the current project version first." >&2
fi
```

The generic templates `examples/systemd/travelynx-osm-update@.*` remain
an alternative for other installations. If the previous template variant
is enabled, disable its timer before switching and let any running
import finish:
`sudo systemctl disable --now "travelynx-osm-update@$(id -un).timer"`.
Do not enable both timers simultaneously. If the unit files are missing,
do not create empty files using a failed `sed | tee` pipeline; fix
existing empty or masked units with `sudo systemctl unmask` and install
the complete configuration.

The timer runs daily at 06:15 Europe/Berlin, usually after the nightly
track reconstruction. Nothing is downloaded before the three-month
interval expires. With `Persistent=true`, a missed check runs after
reboot. To check manually without forcing an import:

```sh
sudo systemctl start travelynx-osm-update.service
sudo journalctl -u travelynx-osm-update.service -n 40 --no-pager
```

Manually starting the service respects the interval and waits for
completion when an update is due. A successfully completed oneshot
service may appear as `inactive (dead)`; the timer remains active.
For the first regular import or troubleshooting:

```sh
sudo journalctl -fu travelynx-osm-update.service
```

During import, check e.g. `docker stats --no-stream` and
`df -h ~/docker/travelynx/osm` in a second terminal. After importing,
check the status again and run a route test. If the import exceeds the
resource limit, investigate before raising limits or forcing downloads.
A separate complete test on the target server is still pending; the
offline tests use simulated files only.

For an immediate update (large download):

```sh
python3 dockerBuild/travelynx/scripts/update-osm.py --directory "$PWD/osm" --force
```

Download and import take place in a temporary directory on the same
filesystem. The one-shot import container is limited to 1.5 CPUs and
2 GiB RAM (no additional container swap); it uses the existing image.
There must be sufficient free disk space for the PBF, import files
and new SQLite database. The new file is installed atomically only
after SQLite integrity and plausibility checks; the normal containers
retain their read-only mount. Running routers read their already-open
file, later routers read the new file. On error, the active database
and archived routes are preserved. No Docker rebuild is needed just
for the regular update. `--force` ignores the interval, but not the
safety checks.

To disable:

```sh
sudo systemctl disable --now travelynx-osm-update.timer
```

This disables future checks only and leaves any import already running
undisturbed. The IRIS service and Docker stack remain unchanged.
For a regular application update, the units do not need to be installed
again as long as their configuration remains the same.


### Final review notes

After updating to schema v81, users need to sign in again.
Old nonpublic share links must be recreated. Existing API tokens
continue to work. If access is exclusively over HTTPS, the local
`travelynx.conf` can additionally set `secure_cookies => 1,`.
Webhooks are disabled by default. Enable them explicitly only when
needed using `disable_webhooks => 0,` and set the exact target URL with
`allowed_webhook_urls => ['https://example.org/hook'],`.
An unconfigured filter does not block direct URLs.

Traewelling synchronization is disabled by default. No OAuth or account
integration routes are registered, and the normal worker does not launch
the synchronization command. Explicitly enable it with
`disable_traewelling => 0,` and configure both OAuth credentials in the
`traewelling` section of `travelynx.conf`. Without both credentials the
integration stays disabled. Restart the application after changing these
settings. Existing linked account data is retained.

Existing systemd units are unchanged. The OSM update additionally
monitors free disk space during import (at least 1 GiB reserve).
A damaged SQLite graph is replaced only with explicit manual
authorization. Select the correct region:

```bash
cd ~/docker/travelynx
python3 dockerBuild/travelynx/scripts/update-osm.py --directory "$PWD/osm" --force --repair-invalid-graph
```

This command is intended only to repair a genuinely unreadable graph,
not for regular updates. Existing journey data is unchanged.
The configured timer continues checking daily whether the three-month
interval has elapsed. Existing routes are not recalculated.

List versions of the direct dependencies installed in the running image:
```bash
docker compose exec web perl scripts/check-dependencies.pl
```

A one-time security check of the running Docker image is described in
[security-audit.md](security-audit.md).

## Isolated integration tests before deployment

Build the new image in the checkout as usual, but do not recreate
the running services yet:

```bash
cd ~/docker/travelynx/dockerBuild/travelynx
docker build --build-arg travelynx_version=2.22.11 -t travelynx-local:2.22.11 .
bash scripts/run-integration-tests.sh
```

The runner requires Docker Compose with `--wait` and the local images
`postgres:16` and `travelynx-local:2.22.11`. Select another already-built
application tag with `TRAVELYNX_TEST_IMAGE`. No images are downloaded
automatically. It runs `prove -l t` using the application from the new
image and the tests from the checkout. Python and JavaScript tests
continue to run separately, for example in CI.

After a failure, individual existing Perl test files may be specified
explicitly, for example:

```bash
bash scripts/run-integration-tests.sh t/journey-edit.t t/journey-stats.t
```

This run also uses a newly created isolated database and verifies the
connection before starting the tests. After correcting the failure,
repeat the full run without arguments.

The test stack has a randomly generated, reported Compose project name,
a new PostgreSQL database named `travelynx_ci_test`, its own volume and
an internal network with no published ports. The test configuration,
tests and Dockerfile for the source-code test are mounted read-only.
For historical migration v68 to v69, a small synthetic platform direction
dataset from `t/fixtures/dbdb` is mounted only in the test container
at `/app/ext/dbdb`. This lets the test work without the external DBDB
submodule. The test data is not real platform information and must never
be used in the production installation. Private configuration, production
volumes, the OSM graph and Docker socket are not mounted.
Before testing, the database configuration and actual database name
are verified. The test containers have no external data access and no
web or worker services run in the test stack. Timetable service outages
are simulated.

Even when tests fail, the runner removes only its own project's
resources. A hard interruption (e.g. power failure or SIGKILL) can
leave the temporary project behind. Identify it by its reported
`travelynx-test-...` name. Never clean up the production Compose project
with `down --volumes`.

Deploy the new image as usual only after successful testing, e.g. using
the configured `travelynx-iris-update.service`. No additional systemd unit,
persistent test container or new database migration is needed.

For a **new production database**, historical migration v68 to v69
still requires the real platform direction dataset at `ext/dbdb/s`
in the build context. If the submodule is registered in the Git
checkout, fetch it with `git submodule update --init --recursive`.
If only an empty copy of the directory exists, restore the real
source. The test fixture is not a substitute. A production database
already migrated to v69 or newer does not require the old migration
again.
