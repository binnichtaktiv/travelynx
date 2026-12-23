#!/usr/bin/env perl
# SPDX-License-Identifier: MIT
use strict;
use warnings;
use Test::More;
use lib 'lib';

BEGIN {
	# This model uses the application's Perl modules, but the test needs no DB.
	for my $dependency (qw(DateTime DateTime::Format::Strptime GIS::Distance JSON List::MoreUtils)) {
		my $path = $dependency =~ s{::}{/}gr;
		plan skip_all => "Missing $dependency" unless eval { require "$path.pm"; 1 };
	}
}
use Travelynx::Model::Journeys;

{
	package Local::PeriodDB;
	sub new { bless { rows => $_[1], calls => [] }, $_[0] }
	sub query {
		my ($self, $sql, @bind) = @_;
		push @{$self->{calls}}, [$sql, @bind];
		return $self;
	}
	sub hashes { $_[0] }
	sub each { @{$_[0]{rows}} }
}

{
	# Simulates only the SELECT projection (not a PostgreSQL query plan).
	# The real SQL and API are exercised by t/journey-stats.t.
	package Local::SummaryDB;
	sub new { bless { rows => $_[1], calls => [] }, $_[0] }
	sub select {
		my ($self, $table, $columns, $where, $options) = @_;
		push @{$self->{calls}}, [$table, $columns, $where, $options];
		my @rows;
		for my $row (@{$self->{rows}}) {
			my %projected;
			for my $col (@$columns) {
				if (ref $col) {
					my @keys = $$col =~ /user_data->'([^']+)'/g;
					$projected{user_data} = {map { $_ => $row->{user_data}{$_} } @keys};
				}
				else {
					$projected{$col} = $row->{$col};
				}
			}
			push @rows, \%projected;
		}
		return bless {rows => \@rows}, __PACKAGE__;
	}
	sub expand { $_[0] }
	sub hashes { $_[0] }
	sub each { @{$_[0]{rows}} }
}

my $journeys = Travelynx::Model::Journeys->new();
my $db = Local::PeriodDB->new([
	{period => 2026, num_trains => 10, km_route => 733},
	{period => 2001, num_trains => 1, km_route => 0},
]);
my @years = $journeys->get_years(uid => 42, db => $db);
is_deeply(\@years, [
	[2026, 2026, {num_trains => 10, km_route => 733}],
	[2001, 2001, {num_trains => 1, km_route => 0}],
], 'year list preserves descending SQL order and summary values');
is(scalar @{$db->{calls}}, 1, 'one query regardless of year count');
is_deeply([@{$db->{calls}[0]}[1..$#{$db->{calls}[0]}]], [42], 'year query is user scoped');
like($db->{calls}[0][0], qr/extract\(year from real_departure at time zone 'Europe\/Berlin'\)/,
	'year groups are in the history timezone');

$db = Local::PeriodDB->new([
	{period => 12, num_trains => 0, km_route => 0},
	{period => 1, num_trains => 2, km_route => 31.5},
]);
my @months = $journeys->get_months_for_year(uid => 42, year => 2026, db => $db);
is(scalar @months, 12, 'month navigation contains all months');
is_deeply($months[0], ['2026/01', 'Januar', {num_trains => 2, km_route => 31.5}], 'occupied January');
is_deeply($months[1], ['2026/02', 'Februar'], 'empty February has no summary');
is_deeply($months[11], ['2026/12', 'Dezember', {num_trains => 0, km_route => 0}], 'cancelled-only month is preserved');
is(scalar @{$db->{calls}}, 1, 'one query regardless of month count');
is_deeply([@{$db->{calls}[0]}[1..$#{$db->{calls}[0]}]], [42,2026,2026], 'month query binds user and year boundaries');
like($db->{calls}[0][0], qr/real_departure\s*>=.*?and real_departure\s*</s, 'half-open timestamp range');

$db = Local::PeriodDB->new([]);
is_deeply([$journeys->get_years(uid => 42, db => $db)], [], 'no year links when history is empty');
@months = $journeys->get_months_for_year(uid => 42, year => 2026, db => $db);
is(scalar(grep { defined $_->[2] } @months), 0, 'all months disabled when history is empty');
$db = Local::PeriodDB->new([{year => 2026}, {year => 2000}, {year => 1999}]);
is_deeply([$journeys->get_nav_years(uid => 42, db => $db)],
	[[2026,2026],[2000,2000],[1999,1999]], 'year navigation remains descending');
like($db->{calls}[0][0], qr/extract\(year from real_departure at time zone 'Europe\/Berlin'\)/,
	'year navigation uses the same local calendar as the year summary');
is($db->{calls}[0][1], 42, 'year navigation scoped to user');

$db = Local::PeriodDB->new([{yearmonth=>'1999.12'}, {yearmonth=>'2000.01'}, {yearmonth=>'2026.12'}]);
my @expected = (['1999/12','12.1999'], ['2000/01','Januar'], ['2026/12','12.2026']);
for my $month (1, '01') {
	is_deeply([$journeys->get_nav_months(uid=>42, db=>$db, year=>2000, month=>$month)],
		\@expected, "month navigation accepts month $month without losing neighbours");
}
like($db->{calls}[0][0], qr/to_char\(real_departure at time zone 'Europe\/Berlin', 'YYYY.MM'\)/,
	'month navigation uses the local departure calendar');
is($db->{calls}[0][1], 42, 'month navigation scoped to user');
is_deeply([$journeys->get_nav_months(uid=>42, db=>$db, year=>1999, month=>12)],
	[undef, ['1999/12','Dezember'], ['2000/01','01.2000']], 'first occupied month');
is_deeply([$journeys->get_nav_months(uid=>42, db=>$db, year=>2026, month=>12)],
	[['2000/01','01.2000'], ['2026/12','Dezember'], undef], 'last occupied month');
# Review math is also independent of a database. Missing distance does
# not reduce the average speed, and two message sources count one ride.
my $known = {id=>1, type=>'RE', no=>1, from_name=>'A', to_name=>'B',
	rt_dep_ts=>1_800_000_000, rt_arr_ts=>1_800_003_600, km_route=>60, km_beeline=>50,
	messages=>[[0,'Delay']], user_data=>{him_msg=>[{lead=>'Delay'}, {lead=>'Other'}]}};
my $unknown = {id=>2, type=>'RE', no=>2, from_name=>'B', to_name=>'C',
	rt_dep_ts=>1_800_007_200, rt_arr_ts=>1_800_010_800};
my $review_stats = $journeys->compute_stats($known, $unknown);
my $review = $journeys->compute_review($review_stats, 2024, $known, $unknown);
is($review->{typical_km}, 60, 'average distance excludes unknown distance');
is($review->{typical_kmh}, 60, 'average speed excludes duration without distance');
is($review->{issue_percent}, '50%', 'a journey with two sources of messages counts once');
my %full_year = (%$review_stats, min_travel_real => 365*1440, min_interchange_real=>0);
is($journeys->compute_review(\%full_year, 2024, $known, $unknown)->{traveling_percentage_year},
	'99,7%', 'leap year denominator uses 366 days');
is($journeys->compute_review(\%full_year, 2023, $known, $unknown)->{traveling_percentage_year},
	'100,0%', 'ordinary year denominator uses 365 days');
my $unknown_only = $journeys->compute_review($journeys->compute_stats($unknown), 2024, $unknown);
is($unknown_only->{typical_kmh}, undef, 'unknown average speed not presented as zero');
is($unknown_only->{typical_km}, undef, 'unknown average distance not presented as zero');

is_deeply($review->{top_stations}, [['B',2],['A',1],['C',1]], 'top stations count boarding and alighting');
is_deeply($review->{top_services}, [['RE 1',1],['RE 2',1]], 'public service labels sorted deterministically');
is_deeply($review->{top_connections}, [['A','B',1],['B','C',1]], 'top directional connections include counts');

# A synthetic 5000-ride archive exercises both query projections and
# matching/count semantics without any database or timing threshold.
my $route = [map { ["Station $_", $_, {lat=>52.3,lon=>8.6}] } 1..30];
my @fixtures = map {{
	journey_id => $_, train_id => 'manual', train_type => 'ME', train_line => 'RE6',
	train_no => 123, dep_name => 'Essen Hbf', arr_name => 'Duisburg Hbf',
	sched_dep_ts => 1_800_000_000 + $_*3600, real_dep_ts => 1_800_000_000 + $_*3600,
	sched_arr_ts => 1_800_001_800 + $_*3600, real_arr_ts => 1_800_001_800 + $_*3600,
	distance_route => 14000, distance_beeline => 13000, cancelled => 0,
	route => $route, messages => [[0,'Test message']],
	user_data => {time_quality=>'timetable', operator=>'Example', comment=>'x' x 4096},
}} 1..5000;
my $large_db = Local::SummaryDB->new(\@fixtures);
my @compact = $journeys->get(uid=>42, db=>$large_db, summary=>'history');
is(scalar @compact, 5000, '5000-ride list retains all results');
ok(!defined $compact[-1]{route} && !defined $compact[-1]{messages}, 'no route or message data transferred to list');
is($compact[-1]{user_data}{operator}, 'Example', 'operator search data preserved');
is($compact[-1]{user_data}{time_quality}, 'timetable', 'time quality preserved');
ok(!exists $compact[-1]{user_data}{comment}, 'unrelated backend metadata not transferred');
my ($table,$cols,$where) = @{$large_db->{calls}[0]};
is($table, 'journeys_str', 'ordinary history view used');
is($where->{user_id}, 42, 'summary scoped to user');
ok(!grep({!ref $_ && /^(?:route|messages|polyline|user_data)$/} @$cols), 'no large columns requested');
my @review_rows = $journeys->get(uid=>42, db=>$large_db, summary=>'review');
is($review_rows[0]{km_route}, 14, 'review uses stored distance without geometry');
is_deeply($review_rows[0]{messages}, [[0,'Test message']], 'review keeps message text');
my $large_stats = $journeys->compute_stats(@review_rows);
is($large_stats->{num_trains}, 5000, 'large review complete');
is($large_stats->{km_route}, 70000, 'large review distances unchanged');
is($large_stats->{num_delay_both}, 0, 'large archive does not invent punctuality');
my $large_review = $journeys->compute_review($large_stats, 2027, @review_rows);
is_deeply($large_review->{top_services}, [['RE 6',5000]], 'large annual ranking');
is_deeply($large_review->{top_connections}, [['Essen Hbf','Duisburg Hbf',5000]], 'large connection ranking');
# Quantify representative JSON values omitted from each row. This is
# logical payload size, not actual PostgreSQL wire traffic or speed.
require JSON::PP;
my $json = JSON::PP->new->utf8;
my $full_payload = length($json->encode({map { $_ => $fixtures[0]{$_} } qw(route messages user_data)}));
my $compact_payload = length($json->encode({user_data=>$compact[0]{user_data}}));
cmp_ok($compact_payload, '<', $full_payload, 'summary projects smaller JSON payload');
diag(sprintf('5000-ride synthetic JSON payload: %.2f MiB full -> %.2f MiB summary (selected JSON values only)',
	5000*$full_payload/1048576, 5000*$compact_payload/1048576));

done_testing;
