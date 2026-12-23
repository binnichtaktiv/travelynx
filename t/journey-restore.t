# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use Storable qw(dclone);
use lib 'lib';
use Travelynx::Helper::JourneyRestore qw(exported_journey restore_track_options restore_corrections);
use Travelynx::Helper::OSMRoute qw(route_signature saved_corrections);

my $row = {
	train_type => 'RE', backend_id => 7, dep_eva => 1, arr_eva => 3,
	dep_name => 'A', arr_name => 'C', sched_dep_ts => 100, sched_arr_ts => 200,
	real_dep_ts => 110, real_arr_ts => 210,
	route => [['A',1,{lon=>8,lat=>52}], ['B',2,{lon=>8.1,lat=>52}], ['C',3,{lon=>8.2,lat=>52}]],
	polyline => [[8,52,1],[8.05,52],[8.06,52,undef],[8.1,52,2],[8.2,52,3]],
};
my $old = exported_journey($row);
is($old->{rt_dep_ts}, 110, 'actual time mapped');
my ($legacy,$error) = restore_track_options($row);
is($error, undef, 'legacy export accepted');
is($legacy->{source}, 'backend', 'legacy source not guessed');
is($legacy->{from_eva}, 1, 'legacy origin');
is($legacy->{to_eva}, 3, 'legacy destination uses arrival, not departure');
is_deeply($legacy->{polyline}, $row->{polyline}, 'legacy geometry unchanged');
is((restore_track_options({%$row, polyline=>[]}))[0], undef, 'empty track remains absent');
is_deeply((restore_track_options({%$row, polyline=>[[8,52,1]]}))[0]{polyline},
	[[8,52,1]], 'legacy one-point geometry preserved without inventing a track');
like((restore_track_options({%$row, polyline=>[[8,52],[900,52]]}))[1], qr/Invalid/, 'invalid geometry rejected');
like((restore_track_options({%$row, polyline_source=>'bogus'}))[1], qr/Unknown/, 'invalid source rejected');
like((restore_track_options({%$row, polyline_source_metadata=>[]}))[1], qr/metadata/, 'invalid metadata rejected');

$row->{polyline_source} = 'osm';
$row->{polyline_origin_eva} = 10;
$row->{polyline_destination_eva} = 30;
$row->{polyline_source_metadata} = {
	router_version => 7, correction => {
		version => 1, route_signature => route_signature($old,0,2),
		constraints => {0 => [['Via',77,{lon=>8.05,lat=>52}]]},
	},
};
my $original = dclone($row);
my ($track) = restore_track_options($row);
is($track->{source}, 'osm', 'OSM provenance preserved');
is($track->{from_eva},10,'recorded origin preserved');
is($track->{to_eva},30,'recorded destination preserved');
is_deeply($track->{source_metadata},$row->{polyline_source_metadata},'OSM correction metadata preserved');

# Migration may change backend ID and the instance-specific station IDs.
my $map = sub { $_[0] + 100 };
my ($mapped) = restore_track_options($row,$map);
is_deeply([map { $_->[2] } grep { defined $_->[2] } @{$mapped->{polyline}}], [101,102,103], 'marker IDs remapped');
is($mapped->{from_eva},110,'origin remapped');
is($mapped->{to_eva},130,'destination remapped');
my $fresh = {%$old, backend_id=>8, from_eva=>101, to_eva=>103,
	route=>[map { [$_->[0],$map->($_->[1]),$_->[2]] } @{$old->{route}}]};
ok(restore_corrections($mapped,$old,0,2,$fresh,0,2,$map),'valid correction rebound after migration');
my $saved = saved_corrections($fresh,$mapped,0,2);
is($saved->{0}[0][1],177,'correction via ID remapped');
is($mapped->{source_metadata}{router_version},7,'router metadata retained');
is_deeply($row,$original,'source export not mutated');
my $stale = dclone($mapped);
$stale->{source_metadata}{correction}{route_signature} = 'old';
ok(!restore_corrections($stale,$old,0,2,$fresh,0,2,$map),'stale correction not reactivated');
is_deeply(saved_corrections($fresh,$stale,0,2),{},'stale correction ignored');
is((restore_track_options({%$row, polyline_source=>'gpx'}))[0]{source},'gpx','GPX source retained');
done_testing;
