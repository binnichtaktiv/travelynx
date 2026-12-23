#!/usr/bin/env perl
# SPDX-License-Identifier: AGPL-3.0-or-later
# Run in a disposable container with the actual deployment's read-only mounts.
# No DB migrations, live workers, HTTP requests or emails.
use strict;
use warnings;
use lib 'lib';
use File::Basename qw(dirname);
use File::Temp qw(tempfile);
use Travelynx;

my $check_osm = @ARGV == 1 && $ARGV[0] eq '--osm';
die "Usage: check-docker-runtime.pl [--osm]\n" if @ARGV && !$check_osm;
die "Container is running as root\n" if $> == 0;
die "Cannot read travelynx.conf as UID $>\n"
    unless -f 'travelynx.conf' && -r 'travelynx.conf';
my ($mail_file) = grep { -f $_ && -r $_ }
    ('/local/email-transport.sh', 'local/email-transport.sh');
die "Cannot read email-transport.sh as UID $>\n" unless defined $mail_file;
die "Application code is writable\n" if -w 'lib/Travelynx.pm';
die "Missing built-in account privacy template\n"
    unless -f 'templates/privacy.html.ep' && -r 'templates/privacy.html.ep'
        && !-l 'templates/privacy.html.ep';
system('sh', '-n', $mail_file) == 0
    or die "Invalid email-transport.sh\n";

my $app = Travelynx->new(mode => 'production');

# Test creation of an actual temporary file, not just the permission bits.
# Never touch the real PID file or a cache entry from a real train.
my $pid = $app->config->{hypnotoad}{pid_file}
    // $app->home->child('hypnotoad.pid')->to_string;
for my $directory ('/tmp', dirname($pid)) {
    my ($fh, $file) = tempfile('travelynx-check-XXXXXXXX', DIR => $directory);
    close $fh or die "Cannot close temporary file: $!\n";
    unlink $file or die "Cannot remove temporary file: $!\n";
}

for my $method (qw(cache_iris_main cache_iris_rt)) {
    my $cache = $app->$method;
    my $key = 'travelynx-runtime-check-' . $$ . '-' . time . '-' . rand();
    my $value = 'runtime-permission-check';
    $cache->set($key, $value);
    my $actual = $cache->get($key);
    $cache->remove($key);
    die "Cache access failed: $method\n"
        unless defined $actual && $actual eq $value;
    print "$method: OK\n";
}

if ($check_osm) {
    # Query the mounted graph in SQLite's read-only mode, like the router.
    system('python3', '-c', <<'PYTHON') == 0 or die "OSM graph check failed\n";
import os
import sqlite3
from pathlib import Path

path = Path(os.environ.get("TRAVELYNX_OSM_RAIL_DB") or "/var/lib/travelynx/osm/rail.sqlite")
with sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True) as db:
    if db.execute("SELECT 1 FROM nodes LIMIT 1").fetchone() is None:
        raise RuntimeError("empty OSM graph")
print("Read-only OSM graph: OK")
PYTHON
}

print "Runtime permissions OK (UID $>)\n";
