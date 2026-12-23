# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;
use Test::More;
use Travelynx::Helper::HistoryView qw(history_matches_query format_stat_minutes rank_history);

my $ride = {
	type => 'NX', line => 'RE3', no => 12345,
	from_name => 'Dortmund Hbf', to_name => 'Essen Hbf',
	from_ds100 => 'EDO', to_ds100 => 'EE',
	user_data => {operator => 'National Express', operators => ['DB Regio']},
};
for my $query ('RE 3', 'RE3', 're  3', 'NX 12345', '12345 Essen',
	' Dortmund  ESSEN ', 'Dortmund RE 3', 'National Express', 'DB Regio',
	'Hbf', 'EDO', '') {
	ok(history_matches_query($ride, $query), "matches $query");
}
for my $query ('RE 6', 'Essen ICE', 'Berlin') {
	ok(!history_matches_query($ride, $query), "does not match $query");
}
ok(!history_matches_query({%$ride, line => 'RE6', no => '3'}, 'RE 3'),
	'train designation does not combine unrelated number and line');
ok(history_matches_query({%$ride, type => 'ICE', no => 123, line => '10'}, 'ICE123'),
	'compact long-distance train number');
ok(history_matches_query({%$ride, type => 'RE', line => ' 6 ', no => 42}, 'RE 6'),
	'compact line suffix');
ok(history_matches_query({type => 'ICE', no => 123}, 'ICE 123'), 'optional fields missing');
ok(history_matches_query({type => 'NX', line => '3', no => 12345}, 'Linie 3'), 'public fallback line label searchable');
ok(history_matches_query({from_name => 'Köln Hbf'}, 'KÖLN'), 'Unicode case insensitive');
ok(!history_matches_query($ride, '.*'), 'literal query, not regular expression');
is(format_stat_minutes(0), '0 min', 'known zero');
is(format_stat_minutes(58), '58 min', 'minutes only');
is(format_stat_minutes(615), '10 h 15 min', 'hours and minutes');
is(format_stat_minutes(3003), '50 h 03 min', 'does not wrap years at 24 hours');
is(format_stat_minutes(-62.8), '-1 h 02 min', 'signed delays, truncated to minutes');
is(format_stat_minutes(-1), '-1 min', 'negative delay below an hour');
is(format_stat_minutes(undef), '', 'unknown distinct from zero');
# Copied, estimated, and missing timestamps must not outrank independently
# recorded journeys, including early trains and independently known zero.
my %times = (sched_dep_ts => 1000, sched_arr_ts => 4600, rt_dep_ts => 1000, rt_arr_ts => 4600);
my @rides = (
	{%times, id => 1, is_manual => 1, user_data => {time_quality => 'timetable'}},
	{%times, id => 2, is_manual => 1, rt_arr_ts => 9000, user_data => {time_quality => 'estimated'}},
	{%times, id => 3, is_manual => 1, user_data => {time_quality => 'actual'}},
	{%times, id => 4, is_manual => 1, user_data => {time_quality => 'actual', time_comparison => {dep => 'true', arr => 'true'}}},
	{%times, id => 5, rt_arr_ts => 4480},
	{%times, id => 6, rt_arr_ts => 5200},
	{%times, id => 7, rt_arr_ts => 5200},
	{%times, id => 8, rt_arr_ts => 0},
	{%times, id => 9, cancelled => 1, rt_arr_ts => 100000},
);
my @ranked = rank_history('delay_arr', 'desc', @rides);
is_deeply([map { $_->{id} } @ranked], [7,6,4,5], 'arrival delays exclude unsupported evidence and cancelled trains');
is_deeply([map { $_->{rank_value} } @ranked], [10,10,0,-2], 'signed values in minutes, including known zero');
is_deeply([map { $_->{id} } rank_history('delay_arr', 'asc', @rides)], [5,4,6,7], 'ascending with stable ID tie-breaker');
is_deeply([map { $_->{id} } rank_history('delay_dep', 'desc', @rides)], [8,7,6,5,4], 'departure evidence independent of missing arrival');
is_deeply([map { $_->{id} } rank_history('rt_duration', 'desc', @rides)], [7,6,4,3,5], 'actual duration excludes estimates and planned fallback');
is_deeply([map { $_->{id} } rank_history('sched_duration', 'desc', @rides)], [8,7,6,5,4,3,2,1], 'planned duration includes timetable-only journeys');
is(scalar rank_history('delay_arr', 'desc', @rides[0..2]), 0, 'no fabricated zero delays');
ok(!exists $rides[5]{rank_value}, 'source records not changed');
@ranked = rank_history('delay_arr', 'desc', map { {%times, id => $_, rt_arr_ts => 4600 + $_ * 60} } 1..120);
is(scalar @ranked, 100, 'ranking limited after evidence filtering');
is($ranked[0]{id}, 120, 'top value preserved');
is($ranked[-1]{id}, 21, 'limit applied after ordering');
done_testing();
