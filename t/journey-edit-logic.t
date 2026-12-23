# SPDX-License-Identifier: MIT
use strict;
use warnings;
use Test::More;
use lib 'lib';
use Travelynx::Helper::JourneyEdit qw(route_indexes reconcile_route manual_time_edit shift_route_times);
use Travelynx::Helper::MapGeometry qw(ride_polyline_indices);
use Travelynx::Helper::JourneyDetails qw(journey_timing);
use Travelynx::Helper::OSMRoute qw(route_signature);

my $a = ['A', 1, {lat => 52, lon => 8, sched_dep => 100}];
my $b = ['B', 2, {lat => 52, lon => 8.1, sched_arr => 130}];
my $c = ['C', 3, {lat => 52, lon => 8.2, sched_arr => 200}];
my $later_a = ['A', 1, {lat => 52, lon => 8, sched_dep => 160}];
my $untimed_a = ['A', 1, {lat => 52, lon => 8}];
my $journey = {
	type => 'RE', backend_id => 1,
	from_eva => 1, from_name => 'A', to_eva => 3, to_name => 'C',
	sched_dep_ts => 100, rt_dep_ts => 100, sched_arr_ts => 200, rt_arr_ts => 200,
	route => [$a, $b, $c], polyline => [[8,52,1],[8.1,52,2],[8.2,52,3]],
	is_manual => 1, user_data => {time_quality => 'timetable', comment => 'keep'},
};
is_deeply([route_indexes($journey)], [0,2], 'original ride');
my $corrected = {%$journey, sched_dep_ts => 105, rt_dep_ts => 105, sched_arr_ts => 210, rt_arr_ts => 210};
is_deeply([route_indexes($corrected)], [0,2], 'unique stops remain identifiable after time correction');
is(route_signature($corrected, route_indexes($corrected)),
	route_signature($journey, route_indexes($journey)), 'time correction alone keeps OSM signature');
my $loop = {%$journey, route => [$a,$b,$later_a,$c], sched_dep_ts => 160, rt_dep_ts => 160};
is_deeply([route_indexes($loop)], [2,3], 'exact repeated occurrence selected');
is_deeply([route_indexes({%$loop, route => [$untimed_a,$b,$later_a,$c]})], [2,3],
	'exact timestamp preferable to earlier timeless occurrence');
is_deeply([route_indexes({%$loop, sched_dep_ts => 140, rt_dep_ts => 140})], [-1,3],
	'no guess for repeated timed departure with no match');
is_deeply([route_indexes({%$loop, sched_dep_ts => 100, rt_dep_ts => 100})], [0,3],
	'newly matching time can select a different occurrence');
isnt(route_signature($loop, 2, 3), route_signature($loop, 0, 3), 'different occurrence changes OSM signature');
is_deeply([route_indexes({%$journey, route => [$c,$b,$a]})], [2,0],
	'backward endpoints detectable by caller');

my $shifted = shift_route_times($loop, {%$loop, sched_dep_ts => 1160,
	rt_dep_ts => 1160, sched_arr_ts => 1200, rt_arr_ts => 1200});
ok($shifted, 'uniform time shift updates saved stop timestamps');
is($shifted->[2][2]{sched_dep}, 1160, 'later stop time shifted');
is($shifted->[1][2]{sched_arr}, 1130, 'intermediate time shifted by same amount');
is($later_a->[2]{sched_dep}, 160, 'source stop not mutated');
is_deeply([route_indexes({%$loop, route => $shifted, sched_dep_ts => 1160,
	rt_dep_ts => 1160, sched_arr_ts => 1200, rt_arr_ts => 1200})], [2,3],
	'repeated occurrence preserved across uniform shift');
ok(!shift_route_times($loop, {%$loop, sched_dep_ts => 165, rt_dep_ts => 165}),
	'nonuniform correction does not invent intermediate times');

my $lookup = sub { [$_[0], 20, {lat => 52, lon => 8.15}] };
my $route = reconcile_route([$a,$b,$c], [qw(A B X C)], $lookup);
is_deeply($route, [$a,$b,$lookup->('X'),$c], 'new waypoint preserves all existing stop metadata');
$route = reconcile_route([$a,$b,$later_a,$c], [qw(A B X A C)], $lookup);
is_deeply($route, [$a,$b,$lookup->('X'),$later_a,$c], 'insertion preserves repeated occurrence metadata');
$route = reconcile_route([$a,$b,$later_a,$c], [qw(B A C)], $lookup);
is_deeply($route, [$b,$lookup->('A'),$c], 'ambiguous removed occurrence does not inherit wrong time');
is_deeply(reconcile_route([$a,$b,$c], [qw(A C)], $lookup), [$a,$c], 'ordinary subset preserved');

my ($times, $data) = manual_time_edit($journey, {sched_dep_ts => 110}, 'timetable', 0);
is_deeply($times, {sched_dep_ts => 110, rt_dep_ts => 110}, 'copied timetable real time moves with plan');
is($data->{comment}, 'keep', 'other user metadata retained');
is($journey->{rt_dep_ts}, 100, 'source timestamps unchanged');
is(journey_timing({%$journey, %$times, user_data => $data})->{delay_dep}, undef,
	'timetable correction does not invent a delay');
($times, $data) = manual_time_edit($journey, {sched_dep_ts => 110, rt_dep_ts => 115}, 'actual', 1);
is($times->{rt_dep_ts}, 115, 'independently edited time not overwritten');
is(journey_timing({%$journey, %$times, user_data => $data})->{delay_dep}, 5/60,
	'independently entered delay available');
($times, $data) = manual_time_edit($journey, {}, 'actual', 1);
is(journey_timing({%$journey, user_data => $data})->{delay_dep}, undef,
	'relabelled copied time not treated as punctual');
my $actual = {%$journey, user_data => {time_quality => 'actual'}, rt_dep_ts => 110};
($times, $data) = manual_time_edit($actual, {rt_dep_ts => 100}, 'actual', 0);
is(journey_timing({%$actual, %$times, user_data => $data})->{delay_dep}, 0,
	'corrected independently known real time can establish punctuality');
($times, $data) = manual_time_edit($journey, {sched_arr_ts => 210}, 'estimated', 1);
is($times->{rt_arr_ts}, 210, 'copied estimate follows edited plan');
($times, $data) = manual_time_edit($actual, {sched_dep_ts => 105}, 'actual', 0);
ok(!exists $times->{rt_dep_ts}, 'independently recorded real timestamp not moved');
($times, $data) = manual_time_edit($actual, {}, 'timetable', 1);
ok(!exists $data->{time_comparison}, 'non-actual edit clears comparison evidence');

my $false_comparison = {%$journey, user_data => {time_quality => 'actual', time_comparison => {dep => 'false'}}};
($times, $data) = manual_time_edit($false_comparison, {rt_dep_ts => 100}, 'actual', 0);
is(journey_timing({%$false_comparison, %$times, user_data => $data})->{delay_dep}, undef,
	'editing a false comparison flag does not establish punctuality');

is_deeply(ride_polyline_indices($journey,0,2), [0,2], 'exact track matched');
my $extra = {%$journey, polyline => [[8,52,1],[8.05,52,99],[8.1,52,2],[8.2,52,3]]};
is_deeply(ride_polyline_indices($extra,0,2), [0,3], 'extra backend markers allowed for unique endpoints');
ok(!ride_polyline_indices({%$extra, polyline => [reverse @{$extra->{polyline}}]},0,2),
	'reversed track not silently used');
ok(!ride_polyline_indices({%$extra, polyline => [[8,52,1], [8.05,52,1], [8.2,52,3]]},0,2),
	'ambiguous start marker not guessed');
ok(!ride_polyline_indices({%$extra, polyline => [[8,52,1], [8.1,52,2]]},0,2),
	'missing endpoint rejected');
is_deeply(ride_polyline_indices({%$extra, from_eva => 10,
	polyline => [[8,52,10],[8.05,52,99],[8.2,52,3]]},0,2), [0,2], 'unambiguous backend EVA alias supported');
done_testing;
