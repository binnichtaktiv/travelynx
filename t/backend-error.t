# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
use Travelynx::Helper::BackendError qw(backend_error_status);

for my $error ('timeout', 'Request timed out', 'connect TIME-OUT', 'deadline exceeded') {
	is(backend_error_status($error), 504, 'timeout is 504');
}
for my $error ('unknown station', 'Unbekannte Station', "Unable to find station 'X'") {
	is(backend_error_status($error), 404, 'unknown station is 404');
}
for my $error (undef, '', 'HTTP 429', 'HTTP 503', 'Connection refused',
	'Invalid JSON', 'TLS handshake failed', 'unexpected response') {
	is(backend_error_status($error), 502, 'other backend error is 502');
}
done_testing;
