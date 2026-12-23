#!/usr/bin/env perl
# SPDX-License-Identifier: MIT

use strict;
use warnings;
use utf8;
use Test::More;
use Time::Local qw(timegm);
use lib 'lib';
use Travelynx::Helper::JourneyDetails qw(journey_time_pair journey_duration format_duration journey_share_text);

sub check {
	my ($name, $journey, $seconds, $basis, $planned) = @_;
	is_deeply journey_duration($journey),
	  {seconds => $seconds, basis => $basis, planned => $planned}, $name;
}

my $start = timegm(0, 25, 9, 15, 4, 2003);
my $end = timegm(0, 28, 12, 15, 4, 2003);
my %historical = (
	sched_dep_ts => $start, sched_arr_ts => $end,
	rt_dep_ts => $start, rt_arr_ts => $end,
	user_data => {time_quality => 'timetable'},
);
check('historical timetable', \%historical, 10980, 'timetable');
is format_duration(journey_duration(\%historical)->{seconds}), '3 h 03 min', 'historical journey duration';
check('actual times coincide with schedule', {%historical, user_data => {time_quality => 'actual'}}, 10980, 'actual');
check('actual duration and planned comparison', {%historical, rt_dep_ts => $start + 300,
	rt_arr_ts => $end + 900, user_data => {time_quality => 'actual'}}, 11580, 'actual', 10980);
check('estimated duration', {%historical, rt_arr_ts => $end + 600,
	user_data => {time_quality => 'estimated'}}, 11580, 'estimated', 10980);
check('old timetable entry with separately edited actual times',
	{%historical, rt_arr_ts => $end + 120}, 11100, 'recorded', 10980);
check('unclassified backend entry', {%historical, user_data => undef}, 10980, 'recorded');
check('cancelled journey displays only scheduled duration',
	{%historical, cancelled => 1, rt_arr_ts => $end + 900}, 10980, 'planned');
check('missing actual times use schedule', {%historical, rt_arr_ts => 0,
	user_data => {time_quality => 'actual'}}, 10980, 'planned');
check('estimated planned fallback', {%historical, rt_arr_ts => 0,
	user_data => {time_quality => 'estimated'}}, 10980, 'estimated-plan');
check('timetable without copied actual timestamps',
	{%historical, rt_dep_ts => undef, rt_arr_ts => undef}, 10980, 'timetable');
check('no complete pair', {sched_dep_ts => $start, rt_arr_ts => $end}, undef, 'unknown');
check('reverse timestamps', {rt_dep_ts => $end, rt_arr_ts => $start}, undef, 'unknown');
check('zero timestamps are absent', {rt_dep_ts => 0, rt_arr_ts => 600}, undef, 'unknown');
check('pre-1970 dates', {rt_dep_ts => -36000, rt_arr_ts => -32400}, 3600, 'recorded');
check('overnight', {rt_dep_ts => timegm(0, 50, 23, 1, 11, 2026),
	rt_arr_ts => timegm(0, 20, 0, 2, 11, 2026)}, 1800, 'recorded');
# In Berlin on 29 March 2026, 01:45 CET to 03:15 CEST is 30 minutes.
check('DST spring transition uses elapsed time', {
	rt_dep_ts => timegm(0, 45, 0, 29, 2, 2026),
	rt_arr_ts => timegm(0, 15, 1, 29, 2, 2026)}, 1800, 'recorded');
is_deeply([journey_time_pair(\%historical)], [$start,$end,'rt'], 'complete recorded pair');
is_deeply([journey_time_pair({%historical, rt_dep_ts => $start+100, rt_arr_ts => 0})],
	[$start,$end,'sched'], 'partial real times never mixed with plan');
is_deeply([journey_time_pair({%historical, rt_dep_ts => $end, rt_arr_ts => $start})],
	[$start,$end,'sched'], 'invalid recorded pair falls back to complete plan');
is_deeply([journey_time_pair({%historical, cancelled => 1, rt_arr_ts => $end+900})],
	[$start,$end,'sched'], 'cancelled journey uses only plan for display');
is_deeply([journey_time_pair({rt_dep_ts => $start, sched_arr_ts => $end})], [], 'mixed endpoints are not an interval');
is format_duration(58*60), '58 min', 'under an hour';
is format_duration(3600), '1 h 00 min', 'whole hour';
is format_duration(27*3600+5*60), '27 h 05 min', 'hours do not wrap';
is format_duration(62), '1 min 2 s', 'seconds retained';
is format_duration(42), '42 s', 'under a minute';
is format_duration(undef), '', 'no formatted duration if unknown';
is format_duration(-20), '', 'no negative duration';

# Shared public/private share text must not claim unknown punctuality.
{
	package Local::ShareDate;
	sub strftime { '14:14' }
}
my %share = (%historical, type => 'RE', no => 67, km_route => 265,
	rt_arrival => bless({}, 'Local::ShareDate'), sched_arrival => bless({}, 'Local::ShareDate'));
is(journey_share_text(\%share), '265 km mit RE 67 – Ankunft um 14:14', 'timetable-only share text has no punctuality claim');
is(journey_share_text({%share, user_data => {}, is_manual => 0}),
	'265 km mit RE 67 – Ankunft pünktlich um 14:14', 'observed punctual arrival retained');
is(journey_share_text({%share, rt_arr_ts => $end+600, user_data => {time_quality => 'actual'}}),
	'265 km mit RE 67 – Ankunft mit +10 um 14:14', 'observed delay retained');
is(journey_share_text({%share, rt_arr_ts => $end+600, user_data => {time_quality => 'estimated'}}),
	'265 km mit RE 67 – Ankunft um 14:14', 'estimated time is not a recorded delay');
is(journey_share_text({%share, rt_arr_ts => 0, sched_arr_ts => 0}), '265 km mit RE 67', 'missing arrival does not invent an arrival time');

done_testing();
