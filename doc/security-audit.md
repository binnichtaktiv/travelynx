# Dependency security audit

As of 22 December 2026. Source inspection is not a substitute for scanning
the actual installed packages. This change does not add scanners to the
normal image, and no package updates take place automatically.

## One-time scan of running images

From the Compose directory, as a user with Docker access:

```bash
cd ~/docker/travelynx
set -o pipefail
bash dockerBuild/travelynx/scripts/audit-runtime.sh 2>&1 | tee travelynx-security-audit.log
```

The scan uses the image IDs of the running web application and PostgreSQL
instance, not just their tags. It starts short-lived scanner containers;
no production database, configuration files or Docker socket are mounted.
It requires internet access and several GB of free space for the temporary
image copy and vulnerability database. The scanners are limited to
2 GiB of RAM and 1.5 CPUs each. The installed Perl versions and
distribution inventory are printed first.
CPAN::Audit is installed in a separate library within a temporary container
and may therefore also report vulnerabilities in its own scanner
dependencies. The preceding inventory helps distinguish these findings.
Trivy checks the original, unmodified images for known package
vulnerabilities. Temporary files are removed after the scan; the scanner
image stays in Docker's cache. The report is not an automatic approval:
reported vulnerabilities need to be assessed for affected version, available
fix and actual usage.

## Source inspection findings

- Materialize 1.0.0: known XSS issues
  ([CVE-2019-11003](https://nvd.nist.gov/vuln/detail/CVE-2019-11003),
  [CVE-2022-25349](https://nvd.nist.gov/vuln/detail/CVE-2022-25349),
  [CVE-2019-11002](https://nvd.nist.gov/vuln/detail/CVE-2019-11002),
  [CVE-2019-11004](https://nvd.nist.gov/vuln/detail/CVE-2019-11004)).
  The autocomplete and tooltips in use render text locally rather than
  HTML; dynamic toast content is escaped. Version-based scanners may
  still flag the old library.
- jQuery 3.6.1 already includes the fixes for
  [CVE-2020-11022](https://nvd.nist.gov/vuln/detail/CVE-2020-11022) and
  [CVE-2020-11023](https://nvd.nist.gov/vuln/detail/CVE-2020-11023).
  This is no guarantee against all future advisories.
- Leaflet 1.5.1: the popup HTML issue
  ([CVE-2025-69993](https://nvd.nist.gov/vuln/detail/CVE-2025-69993)) is
  disputed. The application already passes DOM elements containing text,
  rather than unvalidated HTML strings.
- Perl 5.44: verify [CVE-2026-15534](https://www.cve.org/CVERecord?id=CVE-2026-15534)
  against the installed version and any vendor patches.
  This update does not change the base image.
- Mojolicious: the application should use explicitly configured random
  cookie secrets. See
  [CVE-2024-58134](https://nvd.nist.gov/vuln/detail/CVE-2024-58134).
  Never copy secrets to public logs or treat their length alone as
  evidence of security.

## Webhooks

Webhooks are disabled by default. This can optionally be set explicitly
in the local `travelynx.conf`:

```perl
disable_webhooks => 1,
```

The menu item is removed, the associated route returns 404 and stored
webhooks are not executed. Existing settings are not deleted. If explicitly
needed, administrators can re-enable the feature with `disable_webhooks => 0,`
and an exact `allowed_webhook_urls` list. The change concerns only
user-defined webhooks, not other integrations.


## Findings from 23 December 2026

The scan of the original images reported 11 CPAN advisories, 550 Debian
package findings in the web image, 492 in the database image and 66
in its `gosu` executable. These are not distinct exploitable vulnerabilities:
packages from the same source library are counted multiple times and
Trivy also reports unused features.

- CVE-2026-6653 (libxml2): according to the Debian Security Tracker,
  Trixie has no fix yet. GPX imports must reject DTDs **before** calling
  the XML parser, not only after it returns successfully. UTF-8 and
  US-ASCII are accepted; other legacy XML encodings must be converted to
  UTF-8 before uploading. The existing 10 MiB limit and other parser
  safeguards still apply. This is an application mitigation, not an
  upgrade of libxml2.
- CVE-2026-129891/-129892 (IO::Socket::SSL): concern updating the embedded
  Public Suffix List, which requires write access to the installed module.
  The fork does not call this feature; production modules are root-owned
  and the web and worker processes run without root privileges. Update the
  library when a corrected CPAN release becomes available regardless.
- CPAN-Meta-YAML, libnet and podlators: the confirmed fixed module
  versions are listed as minimum requirements in the cpanfile.
  The image build verifies these versions. The Carton snapshot is still
  not used by the Docker build.
- Mojolicious: starting with 9.46, the app generator's weak random number
  generation is fixed (CVE-2024-58135). Updating does not replace
  previously issued cookie secrets. Use your own cryptographically random
  secret in the local configuration. Do not print it to logs.
- Perl 5.44.0, Unicode-LineBreak 2019.001 and File::Temp: open advisories
  with no fix reported by this scan. Do not misleadingly suppress them.
- App-cpanminus 1.7049: the advisory identifies versions up to 1.7047;
  the Docker build explicitly uses an HTTPS mirror.
- `gosu`: the Go standard library includes several TLS advisories.
  `gosu` switches user identity at container startup and executes the
  target program; prefer a new release of the official PostgreSQL
  image over a local replacement.

Continue updating PostgreSQL within major version 16:
`docker compose pull db`, followed by
`docker compose up -d --no-deps --wait db`. Verify the existing backup
first. Do not delete the existing volume. Open findings may remain
even in a fresh image; rerun the scan afterwards.

## Cookie secrets in the running installation

After building the image, from the Compose directory:

```sh
docker compose exec -T web perl scripts/check-cookie-secrets.pl
```

The local check loads the Perl configuration using Mojolicious' Config
plugin with the application name, web mode (production by default)
and MOJO_CONFIG if set, as during web startup. It starts neither
travelynx nor a migration, and does not print secrets or raw
configuration errors. It checks for an explicit, nonempty list,
at least 32 characters per secret, obvious placeholders or repeated
patterns and duplicate keys. Old verification keys at the end of the
list matter too. Failure returns exit code 1, success returns 0.

This heuristic cannot determine whether a secret was generated
securely or previously disclosed. If its origin is unknown (particularly
with older app generators) or a key is weak or compromised, generate
a new value on your own server, for example with
`openssl rand -hex 32` (256 random bits).
Replace the entire old list in the local `travelynx.conf` with the
new key. Do not retain old keys for verification. Do not copy the
generated value into issues or chats.

After restarting the web and worker services, existing session cookies
will be invalid, requiring users to sign in again. Journeys and database
data remain unchanged. The check neither rotates keys automatically
nor prevents normal container startup.

## Checking public HTTPS access and session cookies

From the host, after deploying the image (substitute the real domain):

```sh
python3 -B scripts/check-reverse-proxy.py https://train.example.org
```

The script sends anonymous GET requests to HTTP /login, HTTPS /login
and HTTPS /account/export. It validates the TLS certificate and hostname,
does not follow redirects, store cookies or print their values, and
does not send credentials. Checks cover HTTPS redirection (or a warning
if the HTTP port is unreachable), Secure, HttpOnly, SameSite Lax/Strict,
the session cookie's path and host-only scope, and denial of anonymous
exports. Dynamic responses must include `Cache-Control: no-store`.
HSTS, frame protection, nosniff and Referrer-Policy are also reported.
Failed required checks return exit code 1.

The application sets `Cache-Control: private, no-store` by default on
dynamic responses, along with nosniff, SAMEORIGIN and strict-origin.
Public static files, the offline page, service worker and the HTTP cache
for public autocomplete data retain their existing policy.

Configure the real external URL in the private `travelynx.conf`, e.g.:

```perl
base_url => Mojo::URL->new('https://train.example.org'),
secure_cookies => 1,
```

The Secure default is derived from an HTTPS base_url when not explicitly
set. Account emails use this configured URL even if a request supplies
other Host headers. In production, these emails are not sent without a
valid HTTPS base_url.

The HTTP check cannot inspect the internal proxy configuration, firewall,
all URLs or authenticated sessions. Also check on the server: bind the
web port to loopback (or a private proxy network) only, prevent external
bypass of the HTTPS proxy, and do not accept client-supplied forwarding
headers at the proxy without validation. Configure only genuinely
trusted proxy addresses or networks in Mojolicious. Account events use
the remote address determined by Mojolicious rather than directly
accepting X-Forwarded-For. Without a correctly configured proxy trust
boundary, this may be the proxy address rather than the client address.
Enable HSTS on the HTTPS proxy only if the domain is permanently
available over HTTPS. No global trust rule or proxy configuration change
is installed automatically.

## Timetable service outages

Station-search and departure-board errors for IRIS, DBRIS, HAFAS, EFA
and MOTIS are shown as service errors (502), timeouts (504), or an
unambiguously unknown station (404). Ambiguous station names keep the
selection UI. Error pages do not expose raw provider responses or
credentials. The selected backend is not changed automatically. HTTP
requests remain time-bounded.

IRIS error responses must not replace existing destination or time data
during checkout. The regular worker executes its periodic work and
maintenance passes sequentially; its three-minute and ten-hour delays
begin after the respective pass finishes. Failed passes are logged,
and later passes remain possible. Automatic checkout using already-known
times is not disabled indiscriminately for every outage.
Integration tests exercise simulated error responses and preservation
of the active journey state; see doc/setup.md. These do not measure the
actual availability of external services.
