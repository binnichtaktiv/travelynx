#!/usr/bin/env perl
# SPDX-License-Identifier: MIT
use strict;
use warnings;
use Test::More;
use lib 'lib';
use Travelynx::Helper::JourneyDetails qw(journey_timing);
use Travelynx::Helper::JourneyStats qw(summarize_journeys);
use Travelynx::Helper::MapGeometry qw(geometry_key);
use Travelynx::Helper::OSMRoute qw(ridden_indices ridden_coordinates);

sub journey {
	my ($id, $start, $quality, $dep_delay, $arr_delay) = @_;
	return {id => $id, type => 'RE', no => 42, km_route => 60, km_beeline => 50,
		sched_dep_ts => $start, sched_arr_ts => $start+3600,
		rt_dep_ts => $start+$dep_delay*60,
		rt_arr_ts => $start+3600+$arr_delay*60,
		user_data => {time_quality => $quality}};
}

my $actual = journey(1, 1000000, 'actual', 9, 26);
my $table = journey(2, 2000000, 'timetable', 0, 0);
my $estimate = journey(3, 3000000, 'estimated', 1, 11);
my $early = journey(4, 4000000, 'actual', -1, -2);
my $cancel = {%{journey(5, 5000000, 'actual', 0, 0)}, cancelled => 1};
my $missing = {%{journey(6, 6000000, 'actual', 0, 0)}, rt_arr_ts => 0};
my $unknown = {id => 7, type => 'RE', no => 7, km_route => 60, km_beeline => 50,
	rt_dep_ts => 7000000, sched_dep_ts => 0, rt_arr_ts => 0, sched_arr_ts => 0};
my $on_time = journey(8, 8000000, 'actual', 0, 0);

my $sum = summarize_journeys(sub { $_[0] }, $on_time, $unknown, $missing,
	$cancel, $early, $estimate, $table, $actual);
is $sum->{num_trains}, 7, 'cancelled journey excluded';
is $sum->{km_route}, 420, 'all noncancelled distances included';
is $sum->{num_duration_known}, 6, 'missing arrival falls back only to a valid plan';
is $sum->{timed_km}, 360, 'speed uses only distance with known duration';
is $sum->{min_travel_real}, 386, 'recorded, estimated and planned durations';
is $sum->{min_travel_sched}, 360, 'valid scheduled durations';
is $sum->{num_timing_approx}, 3, 'timetable, estimated and fallback';
is $sum->{num_delay_dep}, 4, 'departure delay only with comparable actual times';
is $sum->{num_delay_arr}, 3, 'arrival delay independently known';
is $sum->{num_delay_both}, 3, 'punctuality denominator from complete comparisons';
is $sum->{num_punctual}, 1, 'copied timetable zero is not punctuality';
is $sum->{delay_dep_strf}, '00:08', 'signed cumulative departure delay';
is $sum->{delay_arr_strf}, '00:24', 'signed cumulative arrival delay';
my $only_table = summarize_journeys(sub { $_[0] }, $table);
is $only_table->{num_delay_both}, 0, 'no punctuality claim for timetable-only history';
is $only_table->{min_travel_real}, 60, 'timetable-only time still counted';
my $only_early = summarize_journeys(sub { $_[0] }, $early);
is $only_early->{delay_dep_strf}, '-00:01', 'negative delay retained';
my $late = journey(9, 9000000, 'actual', 1, 61);
is summarize_journeys(sub { $_[0] }, $late)->{num_hour_delay}, 1, 'late arrival qualifying count';
my $legacy = journey(10, 10000000, undef, 2, 3);
is journey_timing($legacy)->{delay_arr}, 3, 'unlabelled backend data retained';
my $contradiction = journey(11, 11000000, 'timetable', 2, 3);
is journey_timing($contradiction)->{duration}, 3660, 'legacy edited duration preserved';
is journey_timing($contradiction)->{delay_arr}, undef, 'not asserted to be actual delay';
is summarize_journeys(sub { $_[0] })->{num_trains}, 0, 'empty statistics valid';
my $next = journey(12, 1000000+5000, 'actual', 0, 0);
is summarize_journeys(sub { $_[0] }, $next, $actual)->{min_interchange_real},
	0, 'overlap does not count negative wait';

my $quick_actual = {%$on_time, is_manual => 1};
is journey_timing($quick_actual)->{delay_dep}, undef, 'copied actual-only departure not an observed delay';
is journey_timing($quick_actual)->{delay_arr}, undef, 'copied actual-only arrival not an observed delay';
my $manual_on_time = {%$quick_actual, user_data => {time_quality => 'actual',
	time_comparison => {dep => 1, arr => 1}}};
is journey_timing($manual_on_time)->{delay_arr}, 0, 'independent identical timestamps establish punctuality';
my $manual_delayed = {%$actual, is_manual => 1};
is journey_timing($manual_delayed)->{delay_arr}, 26, 'distinct legacy manual times retained';

# A false JSON flag is returned as the text "false" by the lightweight
# PostgreSQL query. It must mean the same thing as decoded JSON false.
for my $flag (0, '0', 'false') {
	my $j = {%$quick_actual, user_data => {time_quality => 'actual',
		time_comparison => {dep => $flag, arr => $flag}}};
	is(journey_timing($j)->{delay_arr}, undef, 'false comparison flag does not establish punctuality');
}
for my $flag (1, '1', 'true') {
	my $j = {%$quick_actual, user_data => {time_quality => 'actual',
		time_comparison => {dep => $flag, arr => $flag}}};
	is(journey_timing($j)->{delay_arr}, 0, 'true comparison flag establishes punctuality');
}
my $no_data = {%$on_time, user_data => undef};
journey_timing($no_data);
is($no_data->{user_data}, undef, 'timing does not vivify missing metadata');

sub interval {
	my ($id, $dep, $arr) = @_;
	return {id => $id, type => 'RE', no => $id,
		rt_dep_ts => $dep, rt_arr_ts => $arr, km_route => 60, km_beeline => 50};
}
my $time = 1_800_000_000;
my $first = interval(21, $time, $time+3600);
my $connection = interval(22, $time+3900, $time+7500);
my $planned_connection = {%$connection, rt_dep_ts => $time+7800, rt_arr_ts => 0,
	sched_dep_ts => $time+3900, sched_arr_ts => $time+7500};
my $planned_first = {%$first, rt_dep_ts => $time+8000, rt_arr_ts => 0,
	sched_dep_ts => $time, sched_arr_ts => $time+3600};
for my $pair ([$first, $connection], [$planned_connection, $first],
	[$connection, $planned_first], [$planned_first, $planned_connection]) {
	my $stats = summarize_journeys(sub {$_[0]}, @$pair);
	is($stats->{min_interchange_real}, 5, 'five minute transfer uses valid complete pairs regardless of input order');
	is($stats->{num_journeys}, 1, 'both rides belong to one journey');
	is_deeply($stats->{inconsistencies}, [], 'no spurious overlap from invalid recorded departure');
}
my $gap = interval(23, $time+7200, $time+10800);
my $long_gap = summarize_journeys(sub {$_[0]}, $gap, $first);
is($long_gap->{min_interchange_real}, 0, 'hour-long gap is not a transfer');
is($long_gap->{num_journeys}, 2, 'hour-long gap starts a new journey');
my $missing_interval = interval(24, $time+3700, 0);
is(summarize_journeys(sub {$_[0]}, $connection, $missing_interval, $first)->{min_interchange_real},
	0, 'unknown intervening ride prevents inferred transfer');
my $long = interval(25, $time, $time+7200);
my $nested1 = interval(26, $time+1800, $time+2700);
my $nested2 = interval(27, $time+4200, $time+5400);
my $after = interval(28, $time+7800, $time+8400);
my $nested = summarize_journeys(sub {$_[0]}, $after, $nested2, $nested1, $long);
is($nested->{min_interchange_real}, 10, 'nested rides do not invent waiting within a longer ride');
is(scalar @{$nested->{inconsistencies}}, 2, 'both overlaps detected');
is_deeply([map {$_->{conflict}{id}} @{$nested->{inconsistencies}}], [25,25], 'overlaps identify the actual covering ride');
is($nested->{num_trains}, 4, 'overlapping rides retained in totals');
is($nested->{min_travel_real}, 165, 'travel duration still sums the individual recorded rides');
my $unknown_distance = {%$connection, km_route => undef, km_beeline => undef};
my $distance_totals = summarize_journeys(sub {$_[0]}, $first, $unknown_distance);
is($distance_totals->{num_distance_known}, 1, 'unknown distance not counted as zero');
is($distance_totals->{min_travel_real}, 120, 'time with missing distance still counted');
is($distance_totals->{min_timed_distance}, 60, 'average speed denominator counts only rides with time and distance');
is($distance_totals->{timed_km}, 60, 'average speed numerator matches the denominator');
my $zero_distance = {%$connection, km_route => 0};
is(summarize_journeys(sub {$_[0]}, $zero_distance)->{num_distance_known}, 1, 'literal zero distance remains known');

my $a = [[52,8],[52.1,8.2],[52.2,8.3]];
my $b = [[52,8],[52.2,8.1],[52.2,8.3]];
is geometry_key($a), geometry_key([reverse @$a]), 'identical reverse track deduplicated';
isnt geometry_key($a), geometry_key($b), 'same endpoints and point count, different tracks retained';
my $loop = {route => [['A',1,{}],['B',2,{}],['A',1,{}],['C',3,{}]],
	polyline => [[8,52,1],[8.1,52.1,2],[8,52,1],[8.2,52.2,3]]};
is_deeply ridden_indices($loop,2,3), [2,3], 'select correct repeated stop occurrence';
is_deeply ridden_coordinates($loop,2,3), [[52,8],[52.2,8.2]], 'lat/lon remains correct';
is ridden_indices($loop,2,2), undef, 'empty segment rejected';
done_testing();
