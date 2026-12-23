# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
use Travelynx::Helper::OSMRoute qw(route_request correction_route correction_polyline
	correction_snapshot ridden_coordinates route_signature correction_plan
	correction_plan_polyline saved_corrections job_corrections);

my @route = (
	['A', 1, {lat => 51, lon => 8}],
	['B', 2, {lat => 52, lon => 9}],
	['A', 1, {lat => 51, lon => 8}],
	['C', 3, {lat => 53, lon => 10}],
);
my @vias = (
	['D', 4, {lat => 51.5, lon => 9}],
	# An EVA may appear elsewhere in the passenger stop sequence.
	['B', 2, {lat => 52, lon => 9}],
);
my $expanded = correction_route(\@route, 1, 3, 2, \@vias);
is_deeply([map {$_->[0]} @$expanded], [qw(A B A D B C)], 'insert vias only in chosen occurrence');
is_deeply([map {$_->[0]} @route], [qw(A B A C)], 'original schedule unchanged');
my ($request) = route_request($expanded, 'rail');
is_deeply($request->{stops}, [[51,8],[52,9],[51,8],[51.5,9],[52,9],[53,10]],
	'route request includes all stops, vias in direction of travel');
for my $segment (undef, -1, 0, 3, 10, '1.2', '1e0') {
	ok(!correction_route(\@route, 1, 3, $segment, \@vias), 'invalid segment rejected');
}
ok(!correction_route(\@route, 1, 3, 2, []), 'no meaningless repeat calculation');
# A large number of extra stops should pass through both conversion stages
# in order, without leaving any routing-only EVA markers in the saved track.
my @many_vias = map {
	["Via $_", 100 + $_, {lat => 51 + $_ / 20, lon => 8 + $_ / 20}]
} 1 .. 20;
my $many_route = correction_route(\@route, 1, 3, 2, \@many_vias);
is(scalar @$many_route, 24, 'more than three waypoints accepted');
is_deeply([@$many_route[3 .. 22]], \@many_vias, 'all waypoints in input order');
my ($many_request) = route_request($many_route, 'rail');
is(scalar @{$many_request->{stops}}, 24, 'all waypoints sent to router');
my ($many_polyline, $many_error) = correction_polyline({
	ok => 1,
	polyline => $many_request->{stops},
	stop_indices => [0 .. 23],
}, $many_route, 2, scalar @many_vias);
is($many_error, undef, 'long route result validated');
is_deeply([map { $_->[2] } grep { defined $_->[2] } @$many_polyline],
	[1, 2, 1, 3], 'only original stop markers retained after many vias');
is_deeply([map { [$_->[1], $_->[0]] } @$many_polyline[3 .. 22]],
	[map { [$_->[2]{lat}, $_->[2]{lon}] } @many_vias], 'all via geometry retained');
my $result = {
	ok => 1,
	polyline => [[51,8],[52,9],[51,8],[51.2,8.5],[51.5,9],[52,9],[53,10]],
	stop_indices => [0,1,2,4,5,6],
};
my ($polyline, $reason) = correction_polyline($result, $expanded, 2, 2);
is($reason, undef, 'valid draft');
is_deeply($polyline, [[8,51,1],[9,52,2],[8,51,1],[8.5,51.2],
	[9,51.5],[9,52],[10,53,3]], 'vias stay in geometry but lose EVA markers');
is_deeply($result->{polyline}[4], [51.5,9], 'router result not modified');
my $journey = {route => \@route, polyline => $polyline, from_eva => 1, to_eva => 3,
	sched_dep_ts => 100, sched_arr_ts => 200, rt_dep_ts => 100, rt_arr_ts => 200,
	type => 'RE', backend_id => 1};
is_deeply(ridden_coordinates($journey, 2, 3), [[51,8],[51.2,8.5],[51.5,9],[52,9],[53,10]],
	'preview uses correct repeated departure occurrence and Leaflet lat/lon');
ok(!ridden_coordinates({%$journey, polyline => [[8,51,1],[10,53,3]]}, 2, 3),
	'reject incomplete marker sequence');
ok(!ridden_coordinates($journey, 3, 2), 'reject backwards occurrence');
my $track = {polyline_id => 123};
my $snapshot = correction_snapshot($journey, $track, 2, 3);
is(correction_snapshot({%$journey, comment => 'changed'}, $track, 2, 3), $snapshot,
	'unrelated change does not invalidate draft');
isnt(correction_snapshot($journey, {polyline_id => 124}, 2, 3), $snapshot,
	'changed saved track invalidates draft');
isnt(correction_snapshot($journey, $track, 0, 3), $snapshot,
	'changed route occurrence invalidates draft');
isnt(correction_snapshot({%$journey, sched_dep_ts => 101}, $track, 2, 3), $snapshot,
	'changed trip time invalidates draft');
isnt(correction_snapshot({%$journey, route => [reverse @route]}, $track, 2, 3), $snapshot,
	'changed schedule invalidates draft');
my ($bad, $error) = correction_polyline({%$result, stop_indices => [0,1,2,4,4,6]}, $expanded, 2, 2);
ok(!$bad && $error, 'invalid router result cannot produce a draft');
# Two corrections on separate occurrences, including repeated passenger EVAs.
my $constraints = {0 => [ $vias[0] ], 2 => \@vias};
my ($combined, $via_indices) = correction_plan(\@route, 0, 3, $constraints);
is_deeply([map {$_->[0]} @$combined], [qw(A D B A D B C)], 'both corrections are routed in order');
is_deeply($via_indices, [1,4,5], 'routing-only occurrence indices tracked');
my ($combined_request) = route_request($combined, 'rail');
my ($combined_polyline) = correction_plan_polyline({
	ok => 1, polyline => $combined_request->{stops}, stop_indices => [0..6],
}, $combined, $via_indices);
is_deeply([map { $_->[2] } grep { defined $_->[2] } @$combined_polyline],
	[1,2,1,3], 'all routing-only EVA markers removed');
my ($removed, $removed_indices) = correction_plan(\@route, 0, 3, {});
is_deeply($removed, \@route, 'removing all constraints restores original stop list');
is_deeply($removed_indices, [], 'no markers to remove');
ok(!correction_plan(\@route, 1, 3, $constraints), 'reject constraint outside ridden section');
ok(!correction_plan(\@route, 0, 3, {2 => []}), 'empty segment not stored');
is_deeply(job_corrections({segment => 2, vias => \@vias}), {2 => \@vias}, 'old jobs remain compatible');
is_deeply(job_corrections({segment => 2, vias => [], constraints => {}}), {}, 'removal request remains empty');

my $signature = route_signature($journey, 0, 3);
my $corrected_track = {source_metadata => {correction => {
	version => 1, route_signature => $signature, constraints => $constraints,
}}};
is_deeply(saved_corrections($journey, $corrected_track, 0, 3), $constraints,
	'previously saved corrections recovered');
is_deeply(saved_corrections($journey, $corrected_track, 2, 3), {},
	'changed occurrence prevents stale correction reuse');
is_deeply(saved_corrections($journey, {}, 0, 3), {}, 'legacy tracks have no known constraints');
my $different_time = {%$journey, rt_dep_ts => 300, sched_dep_ts => 300, no => 999,
	route => [map { [$_->[0], q{} . $_->[1], {%{$_->[2]}, sched_dep => 300}] } @route]};
is(route_signature($different_time, 0, 3), $signature, 'same route can be repeated on another date');
for my $changed (
	{%$journey, route => [reverse @route]},
	{%$journey, route => [@route[0,2,3]]},
	{%$journey, route => [@route[0,1,2], ['C', 30, {lat=>53,lon=>10}]]},
	{%$journey, route => [@route[0,1,2], ['C', 3, {lat=>53,lon=>10.01}]]},
	{%$journey, backend_id => 2},
	{%$journey, from_eva => 9},
	{%$journey, type => 'U'},
	{%$journey, type => 'BUS'},
) {
	ok((route_signature($changed, 0, 3) // '') ne $signature, 'incompatible route not reused');
}
isnt(route_signature($journey, 2, 3), $signature, 'different ridden section not reused');
done_testing;
