# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
use Travelynx::Helper::OSMConfig qw(rail_db_path parallelism timeout_seconds);
use Travelynx::Helper::OSMRoute qw(routing_profile route_request polyline_from_result reconstruction_request ride_result_polyline);

{
	local @ENV{qw(TRAVELYNX_OSM_RAIL_DB TRAVELYNX_OSM_PARALLEL TRAVELYNX_OSM_TIMEOUT)};
	delete @ENV{qw(TRAVELYNX_OSM_RAIL_DB TRAVELYNX_OSM_PARALLEL TRAVELYNX_OSM_TIMEOUT)};
	is(rail_db_path(), '/var/lib/travelynx/osm/rail.sqlite', 'default graph path');
	is(parallelism(), 2, 'default parallelism');
	is(timeout_seconds(), 600, 'default timeout');
	$ENV{TRAVELYNX_OSM_RAIL_DB} = '/other/path.sqlite';
	is(rail_db_path(), '/other/path.sqlite', 'configured graph path');
	for my $value (1, 120, 3600) {
		$ENV{TRAVELYNX_OSM_TIMEOUT} = $value;
		is(timeout_seconds(), $value, 'valid timeout');
	}
	for my $value (0, -1, 3601, '', 'not a number') {
		$ENV{TRAVELYNX_OSM_TIMEOUT} = $value;
		ok(!eval { timeout_seconds(); 1 }, 'invalid timeout rejected');
	}
}

is(routing_profile(' RE '), 'rail', 'regional train');
is(routing_profile('ICE'), 'rail', 'long-distance train');
is(routing_profile(''), 'auto', 'unknown type keeps fallback');
# Preserve compatibility with upstream journey types; no UI expansion.
is(routing_profile('BUS'), undef, 'non-rail rejection unchanged');
is(routing_profile('TRAM'), 'tram', 'legacy tram profile unchanged');
is(routing_profile('U-Bahn'), 'subway', 'legacy subway profile unchanged');

# Synthetic station identifiers and coordinates.
my @route = (
	['Dortmund', 1001, {lat => 51.514, lon => 7.461}],
	['Bochum', 1002, {lat => 51.479, lon => 7.224}],
	['Dortmund', 1001, {lat => 51.514, lon => 7.461}],
);
my ($request, $reason) = route_request(\@route, 'rail');
is($reason, undef, 'valid request');
is_deeply($request, {profile => 'rail', stops => [[51.514,7.461],[51.479,7.224],[51.514,7.461]]}, 'request preserves lat/lon and repeated stops');
my ($missing, $missing_reason) = route_request([['Dortmund', 1001, {lat => 51.514}]], 'rail');
ok(!defined $missing, 'missing coordinate rejected');
like($missing_reason, qr/Koordinaten/, 'reason returned');

my $result = {ok => 1, polyline => [[51.514,7.461],[51.5,7.35],[51.479,7.224],[51.514,7.461]], stop_indices => [0,2,3]};
my ($polyline, $error) = polyline_from_result($result, \@route);
is($error, undef, 'valid geometry accepted');
is_deeply($polyline, [[7.461,51.514,1001],[7.35,51.5],[7.224,51.479,1002],[7.461,51.514,1001]], 'storage uses lon/lat and repeated EVA markers');
is_deeply($result->{polyline}[0], [51.514,7.461], 'router result not modified');
for my $invalid (
	{ %$result, stop_indices => [0,0,3] },
	{ %$result, stop_indices => [0,2,4] },
	{ %$result, stop_indices => [0,3] },
	{ %$result, stop_indices => [0,2,1] },
	{ %$result, polyline => [[91,8], [52,9]] },
	{ %$result, polyline => [[52,181], [52,9]] },
	{ %$result, polyline => [['invalid',8], [52,9]] },
	{ %$result, polyline => {} },
	undef,
) {
	my ($value, $reason) = polyline_from_result($invalid, \@route);
	ok(!defined $value && defined $reason, 'malformed router result rejected');
}
my ($failed, $failure) = polyline_from_result({ok => 0, reason => 'no connection'}, \@route);
is($failure, 'no connection', 'router failure reason preserved');
is(routing_profile('ME', 'RE3'), 'rail', 'regional line resolves unknown operator type');
is(routing_profile('BUS', 'RE3'), undef, 'explicit nonrail type is not overridden');
my @extended = (['Outside', 1, {}], @route);
my ($ride_request) = reconstruction_request(\@extended, 'rail', 1, 3);
is_deeply($ride_request->{ride}, [1,3], 'ridden interval preserved');
is($ride_request->{stops}[0], undef, 'missing coordinates outside ridden route permitted');
my ($partial) = ride_result_polyline({%$result,route_scope=>[1,3]}, \@extended, 1, 3);
is_deeply($partial, $polyline, 'partial route maps to correct original markers');
my ($wrong) = ride_result_polyline({%$result,route_scope=>[0,2]}, \@extended, 1, 3);
ok(!$wrong, 'mismatched partial scope refused');
my ($missing_ride) = reconstruction_request(\@extended, 'rail', 0, 3);
ok(!$missing_ride, 'missing ridden stop is not omitted');
done_testing;
