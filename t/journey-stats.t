#!/usr/bin/env perl

# Copyright (C) 2020 Birte Kristina Friesel <derf@finalrewind.org>
#
# SPDX-License-Identifier: MIT

use Mojo::Base -strict;

# Tests journey entry and statistics

use Test::More;
use Test::Mojo;
use utf8;
use DateTime;
use Mojo::JSON qw(decode_json encode_json);
use File::Temp qw(tempfile);
use Time::HiRes qw(time);
use lib "lib";
use Travelynx::Helper::PolylineCleanup qw(polyline_report prune_unused_osm);
use Travelynx::Helper::OSMFailure qw(journey_failure);

# Include application
use FindBin;
require "$FindBin::Bin/../index.pl";

my $t = Test::Mojo->new('Travelynx');

$t->ua->on( start => sub { $_[1]->req->headers->accept_language('de-DE') } );

if ( not $t->app->config->{db} ) {
	plan( skip_all => 'No database configured' );
}

my $reg_link = $t->app->config->{registration}{link};

$t->app->pg->db->query('drop schema if exists travelynx_test_11 cascade');
$t->app->pg->db->query('create schema travelynx_test_11');
$t->app->pg->db->query('set search_path to travelynx_test_11');
$t->app->pg->on(
	connection => sub {
		my ( $pg, $dbh ) = @_;
		$dbh->do('set search_path to travelynx_test_11');
	}
);

$t->app->config->{mail}->{disabled} = 1;

$ENV{__TRAVELYNX_TEST_MINI_IRIS} = 0;
$t->app->start( 'database', 'migrate' );

my $csrf_token
  = $t->ua->get($reg_link)->res->dom->at('input[name=csrf_token]')
  ->attr('value');

# Successful registration
$t->post_ok(
	$reg_link => form => {
		csrf_token => $csrf_token,
		dt         => 1,
		user       => 'someone',
		email      => 'foo@example.org',
		password   => 'foofoofoo',
		password2  => 'foofoofoo',
	}
);
$t->status_is(200)->content_like(qr{Verifizierungslink});

my $res = $t->app->pg->db->select( 'users', ['id'], { name => 'someone' } );
my $uid = $res->hash->{id};
$res = $t->app->pg->db->select( 'pending_registrations', ['token'],
	{ user_id => $uid } );
my $token = $res->hash->{token};

# Successful verification
$t->get_ok("/reg/${uid}/${token}");
$t->status_is(200)->content_like(qr{freigeschaltet});

# Successful login
$t->post_ok(
	'/login' => form => {
		csrf_token => $csrf_token,
		user       => 'someone',
		password   => 'foofoofoo',
	}
);
$t->status_is(302)->header_is( location => '/' );

$csrf_token
  = $t->ua->get('/journey/add')->res->dom->at('input[name=csrf_token]')
  ->attr('value');
$t->post_ok(
	'/journey/add' => form => {
		csrf_token      => $csrf_token,
		action          => 'save',
		train           => 'RE 42 11238',
		dep_station     => 'EMSTP',
		sched_departure => '2018-10-16T17:36',
		rt_departure    => '2018-10-16T17:36',
		arr_station     => 'EG',
		sched_arrival   => '2018-10-16T18:34',
		rt_arrival      => '2018-10-16T18:34',
		comment         => 'Permit A38',
		time_quality    => 'timetable',
	}
);
$t->status_is(302)->header_is( location => '/journey/1' );

$t->get_ok('/journey/1')
  ->status_is(200)
  ->content_like(qr{M.nster\(Westf\)Hbf})
  ->content_like(qr{Gelsenkirchen Hbf})
  ->content_like(qr{RE 11238})
  ->content_like(qr{Linie 42})
  ->content_like(qr{..:36})
  ->content_like(qr{..:34})
  ->content_like(qr{ca[.] 62 km})
  ->content_like(qr{Luftlinie: 62 km})
  ->content_like(qr{64 km/h})
  ->element_exists('.tlx-map-legend .is-start')
  ->element_exists('.tlx-map-legend .is-end')
  ->content_like(qr{var journeyStops = \[.*?"kind":"start"}s)
  ->text_is('.tlx-journey-duration .tlx-journey-value', '58 min')
  ->text_like('.tlx-journey-duration .tlx-journey-metric-note', qr{Nur Fahrplanzeiten bekannt})
  ->content_like(qr{Permit A38})
  ->content_like(qr{Daten wurden manuell eingetragen});

$t->get_ok('/history/day/2018-10-16.gpx')->status_is(200)
	->content_like(qr{der Streckenverlauf})
	->element_exists('a[href="/history/day/2018-10-16.gpx?allow_station_only=1"]');
$t->get_ok('/history/day/2018-10-16.gpx?allow_station_only=1')->status_is(200)
	->content_like(qr{<trkpt })
	->header_like('Content-Disposition', qr{attachment});

$t->get_ok('/history/sorted')->status_is(200)
	->content_like(qr{Keine Fahrten mit passenden Zeitdaten})
	->element_exists_not('tbody a[href="/journey/1"]');

# Nightly scheduling and the progress fragment against the real, isolated
# PostgreSQL schema. No routing subprocess is needed for these fixtures.
{
	my $db = $t->app->pg->db;
	my $jobs = $t->app->osm_jobs;
	my $night = DateTime->new(year=>2026,month=>3,day=>29,hour=>3,minute=>5,time_zone=>'Europe/Berlin');
	my $next_night = $night->clone->add(days=>1);
	my $queue = sub {
		my ($time) = @_;
		my $queued;
		$jobs->with_worker_lock(sub { $queued = $jobs->enqueue_nightly($_[0], $time->epoch); });
		return $queued;
	};
	is($queue->($night->clone->set(hour=>12)),0,'no automatic job outside local night');
	is($queue->($night),1,'missing geometry schedules job during Berlin DST night');
	my $job = $jobs->latest($uid);
	is($job->{nightly_date},'2026-03-29','local date persisted');
	is($queue->($night),0,'no duplicate queued job');
	is($jobs->enqueue($uid),undef,'nightly and manual use the same queue');
	is($jobs->claim_next->{id},$job->{id},'nightly job claimed');
	my $counts = {total=>1,processed=>1,succeeded=>0,skipped=>0,failed=>1};
	my $journey = $t->app->journeys->get_single(uid=>$uid,journey_id=>1);
	my $failure = journey_failure(1,'Keine plausible Bahnverbindung zwischen Halt 1 und Halt 2 gefunden',$journey->{route});
	$jobs->update_progress($job->{id},$counts,$db,$failure);
	$t->get_ok('/history/reconstruct/status')->status_is(200)
		->header_is('Cache-Control'=>'private, no-store')
		->json_is('/status','running')
		->json_like('/html',qr{1 von 1 Fahrten verarbeitet})
		->json_like('/html',qr{Keine passende Bahnverbindung gefunden})
		->json_like('/html',qr{Abschnitt:})
		->json_like('/html',qr{href="/journey/1"})
		->json_like('/html',qr{RE 42});
	unlike($t->tx->res->json->{html},qr{<!DOCTYPE html>}i,'poll returns only the summary fragment');
	$t->get_ok('/history')->status_is(200)
		->text_is('.tlx-osm-failure-meta strong','RE 42')
		->element_exists('.tlx-osm-failure-open[href="/journey/1"]');
	$jobs->complete($job->{id},$counts,$db);
	is($queue->($night),0,'already completed nightly job cannot be repeated that date');
	is($queue->($next_night),1,'unresolved route retried the next night');
	my $retry = $jobs->claim_next;
	$jobs->update_progress($retry->{id},$counts,$db,$failure);
	$jobs->with_worker_lock(sub {$jobs->recover_interrupted($_[0])});
	is_deeply($jobs->latest($uid)->{failure_details},[],'recovered job has no stale errors');
	$jobs->claim_next;
	$jobs->complete($retry->{id},$counts,$db);

	# Test exact missing-track predicate with only temporary DB writes, then
	# roll them back. Backend/GPX/OSM geometry must not be overwritten.
	{
		my $tx = $db->begin;
		my $entry = $db->select('journeys','*',{id=>1})->hash;
		my $track = $db->insert('polylines',{
			origin_eva=>$entry->{checkin_station_id},
			destination_eva=>$entry->{checkout_station_id},
			polyline=>'[[8,52],[9,53]]',source=>'gpx',
		},{returning=>'id'})->hash->{id};
		my $later = $next_night->clone->add(days=>1);
		$db->update('journeys',{polyline_id=>$track},{user_id=>$uid});
		is($jobs->enqueue_nightly($db,$later->epoch),0,'stored track is not eligible');
		$db->update('journeys',{polyline_id=>undef, cancelled=>1},{user_id=>$uid});
		is($jobs->enqueue_nightly($db,$later->epoch),0,'cancelled ride is not eligible');
		$db->update('journeys',{cancelled=>0,train_type=>'BUS'},{user_id=>$uid});
		is($jobs->enqueue_nightly($db,$later->epoch),0,'known non-rail ride is not eligible');
		$db->update('journeys',{train_type=>'RE'},{user_id=>$uid});
		my $rows = $jobs->journey_candidates($uid,$db,0,'graph-A');
		for my $row (@$rows) {
			ok($jobs->remember_failure($db,$uid,$row->{id},$row->{route_key},'graph-A'),
				'routing failure persisted for unchanged missing journey');
		}
		is(scalar @{$jobs->journey_candidates($uid,$db,1,'graph-A')},0,'nightly cooldown excludes known failures');
		is(scalar @{$jobs->journey_candidates($uid,$db,0,'graph-A')},scalar @$rows,'manual job ignores cooldown');
		is(scalar @{$jobs->journey_candidates($uid,$db,1,'graph-B')},scalar @$rows,'new graph invalidates cooldown');
		$db->update('journeys',{train_line=>'RE99'},{user_id=>$uid});
		is(scalar @{$jobs->journey_candidates($uid,$db,1,'graph-A')},scalar @$rows,'edited line invalidates cooldown');
		# transaction rolls back
	}
	$db->delete('osm_reconstruction_jobs',{user_id=>$uid});
}

$t->get_ok('/history/2018/10')
  ->status_is(200)
  ->content_like(qr{62 km})
  ->text_is('.tlx-history-stat-duration .tlx-journey-value', '58 min')
  ->text_is('.tlx-history-stats > div:nth-child(4) .tlx-journey-value', '0 min')
  ->text_is('.tlx-history-stat-delay-dep dt', 'Abfahrtsverspätung')
  ->text_is('.tlx-history-stat-delay-arr dt', 'Ankunftsverspätung')
  ->text_is('.tlx-history-stat-delay-dep .tlx-journey-value', '—')
  ->text_is('.tlx-history-stat-delay-arr .tlx-journey-value', '—');

$t->get_ok('/history/2018')
  ->status_is(200)
  ->content_like(qr{62 km})
  ->text_is('.tlx-history-stat-duration .tlx-journey-value', '58 min')
  ->text_is('.tlx-history-stats > div:nth-child(4) .tlx-journey-value', '0 min')
  ->text_is('.tlx-history-stat-delay-dep .tlx-journey-value', '—')
  ->text_is('.tlx-history-stat-delay-arr .tlx-journey-value', '—');

$t->get_ok('/history/map')->status_is(200);
# Decode the escaped JSON actually passed to Leaflet, not the old hand-built
# JavaScript string. Order and Unicode escaping are not part of the contract.
my ($stations_json) = $t->tx->res->body =~ /^var stations = (.*);$/m;
my $stations = eval { decode_json($stations_json // '') };
ok(ref $stations eq 'ARRAY', 'map station data is valid JSON');
my %stations = map { $_->[1] => $_->[0] } @{ref $stations eq 'ARRAY' ? $stations : []};
like(join(',', @{$stations{'Münster(Westf)Hbf'} // []}),
	qr/\A51\.956[^,]*,7\.635/, 'Münster marker has latitude then longitude');
like(join(',', @{$stations{'Gelsenkirchen Hbf'} // []}),
	qr/\A51\.504[^,]*,7\.102/, 'Gelsenkirchen marker has latitude then longitude');

$csrf_token
  = $t->ua->get('/journey/add')->res->dom->at('input[name=csrf_token]')
  ->attr('value');
$t->post_ok(
	'/journey/add' => form => {
		csrf_token      => $csrf_token,
		action          => 'save',
		train           => 'RE 42 11238',
		dep_station     => 'EMSTP',
		sched_departure => '2018-11-16T17:36',
		rt_departure    => '2018-11-16T17:45',
		arr_station     => 'EG',
		sched_arrival   => '2018-11-16T18:34',
		rt_arrival      => '2018-11-16T19:00',
		time_quality    => 'actual',
	}
);
$t->status_is(302)->header_is( location => '/journey/2' );

$t->get_ok('/journey/2')->status_is(200)
  ->text_is('.tlx-journey-duration .tlx-journey-value', '1 h 15 min')
  ->text_is('.tlx-journey-duration .tlx-journey-plan', 'Plan: 58 min');

# The previous timetable-only journey has no known delay. The actual
# record has 26 minutes on arrival and 75 minutes of recorded travel.
$t->get_ok('/history/sorted?sort_by=delay-arr&sort_order=asc')->status_is(200)
	->element_exists_not('tbody a[href="/journey/1"]')
	->element_exists('tbody a[href="/journey/2"]')
	->text_like('tbody tr td:last-child', qr/\A\s*\+26\s*\z/);
$t->get_ok('/history/sorted?sort_by=rt-duration')->status_is(200)
	->element_exists_not('tbody a[href="/journey/1"]')
	->text_like('tbody tr td:last-child', qr/\A\s*01:15\s*\z/);
$t->get_ok('/history/sorted?sort_by=sched-duration')->status_is(200)
	->element_exists('tbody a[href="/journey/1"]')
	->element_exists('tbody a[href="/journey/2"]');

$t->get_ok('/history/2018/11')
  ->status_is(200)
  ->content_like(qr{62 km})
  ->text_is('.tlx-history-stat-duration .tlx-journey-value', '1 h 15 min')
  ->content_like(qr{nach Fahrplan: 58 min})
  ->text_is('.tlx-history-stats > div:nth-child(4) .tlx-journey-value', '0 min')
  ->text_is('.tlx-history-stat-delay-dep .tlx-journey-value', '9 min')
  ->text_is('.tlx-history-stat-delay-arr .tlx-journey-value', '26 min');

$t->get_ok('/history/2018')
  ->status_is(200)
  ->content_like(qr{124 km})
  ->text_is('.tlx-history-stat-duration .tlx-journey-value', '2 h 13 min')
  ->content_like(qr{nach Fahrplan: 1 h 56 min})
  ->text_is('.tlx-history-stats > div:nth-child(4) .tlx-journey-value', '0 min')
  ->text_is('.tlx-history-stat-delay-dep .tlx-journey-value', '9 min')
  ->text_is('.tlx-history-stat-delay-arr .tlx-journey-value', '26 min');

$csrf_token
  = $t->ua->get('/journey/add')->res->dom->at('input[name=csrf_token]')
  ->attr('value');
$t->post_ok(
	'/journey/add' => form => {
		csrf_token      => $csrf_token,
		action          => 'save',
		train           => 'ICE 1',
		dep_station     => 'EE',
		sched_departure => '2018-11-17T15:42',
		rt_departure    => '',
		arr_station     => 'BL',
		sched_arrival   => '2018-11-17T19:42',
		rt_arrival      => '',
	}
);
$t->status_is(302)->header_is( location => '/journey/3' );

$t->get_ok('/history/2018/11')
  ->status_is(200)
  ->content_like(qr{513 km})
  ->text_is('.tlx-history-stat-duration .tlx-journey-value', '5 h 15 min')
  ->content_like(qr{nach Fahrplan: 4 h 58 min})
  ->text_is('.tlx-history-stats > div:nth-child(4) .tlx-journey-value', '0 min')
  ->text_is('.tlx-history-stat-delay-dep .tlx-journey-value', '9 min')
  ->text_is('.tlx-history-stat-delay-arr .tlx-journey-value', '26 min');

$t->get_ok('/history/2018')
  ->status_is(200)
  ->content_like(qr{576 km})
  ->text_is('.tlx-history-stat-duration .tlx-journey-value', '6 h 13 min')
  ->content_like(qr{nach Fahrplan: 5 h 56 min})
  ->text_is('.tlx-history-stats > div:nth-child(4) .tlx-journey-value', '0 min')
  ->text_is('.tlx-history-stat-delay-dep .tlx-journey-value', '9 min')
  ->text_is('.tlx-history-stat-delay-arr .tlx-journey-value', '26 min');

# History filters preserve all daily GPX links and work with native controls.
# An empty unfiltered year still returns 404; an empty search is a valid result.
$t->get_ok('/history/2017')->status_is(404);
$t->get_ok('/history/2018?q=NichtExistierenderBahnhof')->status_is(200)
  ->text_is('.tlx-history-filter-note strong', 'Keine passenden Fahrten');
$t->get_ok('/history/2018?q=RE42%20Gelsenkirchen&manual=manual&track=missing')
  ->status_is(200)
  ->text_is('.tlx-history-filter-note strong', '2 passende Fahrten')
  ->element_exists('select.browser-default[name=track] option[value=missing][selected]')
  ->element_exists('a[href="/history/day/2018-10-16.gpx"]')
  ->element_exists_not('.tlx-history-stats');
$t->get_ok('/history/2018?track=present')->status_is(200)
  ->text_is('.tlx-history-filter-note strong', 'Keine passenden Fahrten');
$t->get_ok('/history/2018?quality=timetable')->status_is(200)
  ->element_exists('details.tlx-history-filter-advanced[open]')
  ->element_exists('select.browser-default[name=quality] option[value=timetable][selected]');

# Correction HTTP flow on the isolated test database. Simulate the worker's
# validated result here; the real router has independent offline tests.
{
	my ($graph, $path) = tempfile(UNLINK => 1);
	local $ENV{TRAVELYNX_OSM_RAIL_DB} = $path;
	my $journeys = $t->app->journeys;
	my $jobs = $t->app->osm_jobs;
	my $get = sub { $journeys->get_single(uid => $uid, journey_id => 1, with_polyline => 1) };
	my $original = $get->();
	my $old = [map { [$_->[2]{lon}, $_->[2]{lat}, $_->[1]] } @{$original->{route}}];
	my $new = [@$old];
	splice @$new, 1, 0, [$old->[0][0] + 0.4, $old->[0][1] + 0.3];
	my $store = sub {
		my ($geometry, $source) = @_;
		$journeys->set_polyline(uid => $uid, journey_id => 1,
			edited => $original->{edited} | 0x0040,
			polyline => $geometry, from_eva => $original->{from_eva},
			to_eva => $original->{to_eva}, stats_ts => $original->{rt_dep_ts},
			source => $source);
	};
	my $url = '/journey/1/route-correction';
	$t->get_ok($url)->status_is(404);
	$store->($old, 'osm');
	$t->get_ok('/history/2018?track=present')->status_is(200)
		->text_is('.tlx-history-filter-note strong', '1 passende Fahrt')
		->element_exists('a[href="/journey/1"]')
		->element_exists_not('a[href="/journey/2"]');
	$t->get_ok('/history/2018?track=missing')->status_is(200)
		->text_is('.tlx-history-filter-note strong', '2 passende Fahrten')
		->element_exists_not('a[href="/journey/1"]');
	my $old_km = $get->()->{distance_polyline};
	my $different = [map { [@$_] } @$new];
	$different->[1][0] += 0.1;
	my $mapped = $t->app->journeys_to_map_data(
		journeys => [
			{%$original, polyline => $new},
			{%$original, polyline => $different},
			{%$original, polyline => $new}
		], route_type => 'polyline', include_manual => 1);
	is(scalar @{decode_json($mapped->{polyline_groups}[1]{polylines})}, 2,
		'distinct equal-length geometries both appear on map');
	my @periods = ({year => 2018, month => 10}, {year => 2018}, {});
	my @cached_before = map { $journeys->get_stats(uid => $uid, %$_)->{km_route} } @periods;
	$t->get_ok('/journey/1')->status_is(200)
		->element_exists(".tlx-journey-action-card a[href='$url']")
		->element_exists('form[action="/journey/edit"] button[name=action][value=edit]')
		->element_exists('a[href="/journey/1.json"]')
		->element_exists('a[href="/polyline/1.json"]')
		->element_exists('a[href="/polyline/1.gpx"]')
		->element_exists('a[href="/journey/add?connect_from=1"]')
		->element_exists('a[href="/journey/add?repeat_from=1"]')
		->element_exists('details.tlx-journey-import')
		->element_exists_not('details.tlx-journey-import[open]')
		->element_exists('form[action="/polyline/set"] input[type=file][name=file][required]')
		->element_exists('input[type=radio][name=upload-scope][value=full][checked]')
		->element_exists('input[type=radio][name=upload-scope][value=partial]')
		->element_exists('form[action="/polyline/set"] button[type=submit]')
		->element_exists('button.action-delete[data-id="1"]');
	my $import = $t->tx->res->dom->at('form[action="/polyline/set"]');
	is($import->find('input[type=file]')->size, 1, 'one native file field');
	is($import->find('button[type=submit]')->size, 1, 'one GPX submit button');
	$t->get_ok($url)->status_is(200)->content_like(qr{Route korrigieren});
	my $csrf = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
	# More than three repeated form parameters, with a blank field ignored.
	my @via_inputs = ('EE', 'EG', '', 'EMSTP', 'EE', 'EG');
	my %form = (csrf_token => $csrf, action => 'calculate', segment => 0, via => \@via_inputs);
	my @expected_via_evas = map {
		$t->app->stations->search($_, backend_id => $original->{backend_id})->{eva}
	} grep { length } @via_inputs;
	$t->post_ok($url => form => {%form, csrf_token => 'invalid'})->status_is(400);
	is($jobs->latest_correction($uid, 1), undef, 'invalid CSRF creates no draft');
	$t->post_ok($url => form => {%form, segment => 999})->status_is(302);
	is($jobs->latest_correction($uid, 1), undef, 'invalid segment creates no draft');
	my $queue = sub {
		$t->post_ok($url => form => \%form)->status_is(302);
		my $job = $jobs->latest_correction($uid, 1);
		is($job->{status}, 'queued', 'correction queued');
		is_deeply([map { $_->[1] } @{$job->{correction_request}{vias}}], \@expected_via_evas,
			'all nonempty waypoints are stored in input order');
		is($jobs->latest($uid), undef, 'correction does not replace bulk history');
		is($jobs->latest_correction(-1, 1), undef, 'other user cannot access draft');
		is($jobs->enqueue($uid), undef, 'same per-user concurrency guard');
		is($jobs->claim_next->{id}, $job->{id}, 'worker claims correction');
		$jobs->complete_correction($job->{id}, {polyline => $new, source_metadata => {router_version => 'test'}});
		is_deeply($get->()->{polyline}, $old, 'completed preview has not replaced track');
		for my $i (0 .. $#periods) {
			is($journeys->get_stats(uid => $uid, %{$periods[$i]})->{km_route},
				$cached_before[$i], 'preview does not change cached distance');
		}
		$t->get_ok($url)->status_is(200)->content_like(qr{Neue Route \(Vorschau\)});
		$t->element_exists('#osm-via-list #via-4');
		is($t->tx->res->dom->find('#osm-via-list input[name=via]')->size, scalar @expected_via_evas,
			'all submitted waypoints are shown again after preview');
		return $job->{id};
	};
	my $id = $queue->();
	$t->post_ok($url => form => {csrf_token => $csrf, action => 'discard', job_id => $id})->status_is(302);
	is($jobs->latest_correction($uid, 1), undef, 'discard removes draft');
	is_deeply($get->()->{polyline}, $old, 'discard keeps old route');
	$id = $queue->();
	$t->post_ok($url => form => {csrf_token => $csrf, action => 'apply', job_id => $id})->status_is(302)->header_is(location => '/journey/1');
	is_deeply($get->()->{polyline}, $new, 'explicit adoption changes track');
	is_deeply($get->()->{route}, $original->{route}, 'passenger route retained');
	isnt($get->()->{distance_polyline}, $old_km, 'distance updated');
	my $delta = ($get->()->{distance_polyline} - $old_km) / 1000;
	for my $i (0 .. $#periods) {
		my $after = $journeys->get_stats(uid => $uid, %{$periods[$i]})->{km_route};
		cmp_ok(abs($after - $cached_before[$i] - $delta), '<', 0.00001,
			'confirmed correction refreshes period distance');
	}
	is($jobs->latest_correction($uid, 1), undef, 'adoption removes draft');
	my $track = $jobs->correction_track(undef, $uid, 1, 0);
	is_deeply([map { $_->[1] } @{$track->{source_metadata}{correction}{constraints}{0}}],
		\@expected_via_evas, 'adopted waypoints stored with geometry');
	$t->get_ok($url)->status_is(200)->content_like(qr{Gespeicherte Wegpunkte})
		->element_exists('#osm-via-list #via-4');

	# Repetition shares the exact geometry and its metadata. Later corrections
	# of one journey must not mutate the other's shared track.
	$t->get_ok('/journey/add?repeat_from=1')->status_is(200)
		->element_exists('input[name=reuse_osm]');
	my $repeat_csrf = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
	my %repeat = (
		csrf_token => $repeat_csrf, action => 'save', repeat_from => 1,
		reuse_osm => 1, train => 'RE 42 11238',
		dep_station => 'EMSTP', arr_station => 'EG',
		journey_date => '2018-12-17', departure_time => '17:36', arrival_time => '18:34',
	);
	$t->post_ok('/journey/add' => form => \%repeat)->status_is(302);
	my ($repeat_id) = ($t->tx->res->headers->location // '') =~ m{/journey/(\d+)$};
	ok($repeat_id, 'repeat journey added');
	my $db = $t->app->pg->db;
	my $repeat_track = $jobs->correction_track($db, $uid, $repeat_id, 0);
	is($repeat_track->{polyline_id}, $track->{polyline_id}, 'same route row reused without routing');
	my $repeat_journey = $journeys->get_single(uid => $uid, journey_id => $repeat_id, with_polyline => 1);
	is($repeat_journey->{distance_polyline}, $get->()->{distance_polyline}, 'repeated journey distance updated');
	$t->get_ok("/journey/$repeat_id/route-correction")->status_is(200)
		->element_exists('#osm-via-list #via-4');

	# Editing one journey must not leave a stale OSM geometry attached, nor
	# remove the row shared with another journey. Roll back this test fixture.
	{
		my $tx = $db->begin;
		my @original_names = map { $_->[0] } @{$repeat_journey->{route}};
		my @changed_names = ($original_names[0], 'Essen Hbf', $original_names[-1]);
		is($journeys->update(db => $db, uid => $uid, id => $repeat_id,
			comment => 'Comment changed'), undef, 'comment edit succeeds');
		is($jobs->correction_track($db, $uid, $repeat_id, 0)->{polyline_id},
			$track->{polyline_id}, 'comment edit keeps the shared track');
		is($journeys->update(db => $db, uid => $uid, id => $repeat_id,
			route => \@original_names), undef, 'unchanged route edit succeeds');
		is($jobs->correction_track($db, $uid, $repeat_id, 0)->{polyline_id},
			$track->{polyline_id}, 'equivalent route retains track and corrections');
		is($journeys->update(db => $db, uid => $uid, id => $repeat_id,
			route => \@changed_names), undef, 'changed stop sequence accepted');
		my $changed = $journeys->get_single(db => $db, uid => $uid,
			journey_id => $repeat_id, with_polyline => 1);
		ok(!@{$changed->{polyline} // []}, 'obsolete OSM geometry detached');
		is($changed->{distance_polyline}, undef, 'obsolete polyline distance cleared');
		is($jobs->correction_track($db, $uid, 1, 0)->{polyline_id},
			$track->{polyline_id}, 'other journey still has shared track');

		for my $source (qw(gpx backend)) {
			$journeys->set_polyline(db => $db, uid => $uid, journey_id => $repeat_id,
				edited => $repeat_journey->{edited}, polyline => $new,
				from_eva => $repeat_journey->{from_eva}, to_eva => $repeat_journey->{to_eva},
				source => $source);
			my $before = $db->select('journeys', ['polyline_id'],
				{id => $repeat_id})->hash->{polyline_id};
			is($journeys->update(db => $db, uid => $uid, id => $repeat_id,
				route => \@original_names), undef, "$source route edit succeeds");
			is($db->select('journeys', ['polyline_id'], {id => $repeat_id})->hash->{polyline_id},
				$before, "$source track retained");
			is($journeys->update(db => $db, uid => $uid, id => $repeat_id,
				route => \@changed_names), undef, "$source changed route accepted");
			is($db->select('journeys', ['polyline_id'], {id => $repeat_id})->hash->{polyline_id},
				$before, "$source track is not silently discarded");
		}
		undef $tx; # Roll back the uncommitted test fixture.
	}
	# Same points, different metadata: do not reuse or mutate a corrected row.
	$journeys->set_polyline(db => $db, uid => $uid, journey_id => $repeat_id,
		edited => $repeat_journey->{edited}, polyline => $new,
		from_eva => $repeat_journey->{from_eva}, to_eva => $repeat_journey->{to_eva},
		stats_ts => $repeat_journey->{rt_dep_ts}, source => 'osm',
		source_metadata => {router_version => 'test'});
	isnt($jobs->correction_track($db, $uid, $repeat_id, 0)->{polyline_id},
		$track->{polyline_id}, 'same geometry with different metadata not conflated');
	is_deeply($jobs->correction_track($db, $uid, 1, 0)->{source_metadata},
		$track->{source_metadata}, 'shared source metadata unchanged');
	$db->delete('journeys', {user_id => $uid, id => $repeat_id});

	# Different stop sequence or no opt-in: save normally without a track.
	for my $changed ({route => "EE"}, {reuse_osm => 0}) {
		$t->post_ok('/journey/add' => form => {%repeat, %$changed})->status_is(302);
		my ($new_id) = ($t->tx->res->headers->location // '') =~ m{/journey/(\d+)$};
		ok($new_id, 'additional journey saved');
		ok(!$db->select('journeys', ['polyline_id'], {id => $new_id})->hash->{polyline_id},
			'no accidental reuse');
		$db->delete('journeys', {user_id => $uid, id => $new_id});
	}


	$store->($old, 'osm');
	$id = $queue->();
	# A different OSM track was saved after the preview was computed.
	$store->($new, 'osm');
	$t->get_ok($url)->status_is(200)->content_like(qr{Vorschau nicht mehr aktuell});
	$t->post_ok($url => form => {csrf_token => $csrf, action => 'apply', job_id => $id})->status_is(302);
	ok($jobs->latest_correction($uid, 1), 'stale draft not adopted');
	$store->($old, 'gpx');
	$t->get_ok($url)->status_is(404);
	$t->post_ok($url => form => {csrf_token => $csrf, action => 'apply', job_id => $id})->status_is(404);
	is_deeply($get->()->{polyline}, $old, 'GPX track cannot be replaced');
	$t->get_ok('/journey/1')->status_is(200)->element_exists_not("a[href='$url']");
	# A partial ring track starts with the second occurrence of EVA 1.
	my $ring = {
		from_eva=>1, to_eva=>3, from_name=>'A', to_name=>'C',
		from_latlon=>[52,8], to_latlon=>[52,8.2],
		sched_dep_ts=>300, sched_arr_ts=>400,
		route=>[['A',1,{lat=>52,lon=>8,sched_dep=>100}],
			['B',2,{lat=>52,lon=>8.1}],['A',1,{lat=>52,lon=>8,sched_dep=>300}],
			['C',3,{lat=>52,lon=>8.2,sched_arr=>400}]],
		polyline=>[[8,52,1],[8.1,52.01],[8.2,52,3]],
	};
	my ($ring_distance) = $journeys->get_travel_distance($ring);
	cmp_ok($ring_distance,'>',10,'distance computed for later occurrence in partial ring track');
	is_deeply([@{$ring}{qw(poly_dep_index poly_arr_index)}],[0,2],'distance uses exact ridden markers');

	# Upload a GPX with separated tracks, wrong endpoints and then a valid one.
	my $upload_csrf = $t->tx->res->dom->at('form[action="/polyline/set"] input[name=csrf_token]')->attr('value');
	my $segment = '<trkseg>' . join('', map { qq{<trkpt lon="$_->[0]" lat="$_->[1]"/>} } @$old) . '</trkseg>';
	my $gpx = sub { qq{<gpx xmlns="http://www.topografix.com/GPX/1/1">$_[0]</gpx>} };
	my $upload = sub {
		my ($xml, $scope) = @_;
		$t->post_ok('/polyline/set' => form => {
			csrf_token => $upload_csrf, id => 1,
			%{ $scope // {'upload-scope' => 'full'} },
			file => {content => $xml, filename => 'route.gpx'},
		});
	};
	# Reject missing, unknown, duplicate and mixed scope parameters.
	for my $scope ({}, {'upload-scope' => 'unknown'},
			{'upload-scope' => ['full', 'partial']},
			{'upload-scope' => 'full', 'upload-partial' => 1},
			{'upload-full' => 1, 'upload-partial' => 1}) {
		$upload->($gpx->("<trk>$segment</trk>"), $scope);
		$t->status_is(400);
		is_deeply($get->()->{polyline}, $old, 'invalid scope leaves geometry unchanged');
	}
	$upload->($gpx->("<trk>$segment</trk><trk>$segment</trk>"));
	$t->status_is(400)->content_like(qr/mehrere Tracks/);
	is_deeply($get->()->{polyline}, $old, 'multiple tracks leave old geometry unchanged');
	$upload->($gpx->('<trk><trkseg><trkpt lon="0" lat="0"/><trkpt lon="1" lat="1"/></trkseg></trk>'));
	$t->status_is(400);
	is_deeply($get->()->{polyline}, $old, 'unrelated track leaves geometry unchanged');
	$upload->($gpx->("<trk>$segment</trk>"));
	$t->status_is(302)->header_is(Location => '/journey/1');
	is_deeply($get->()->{polyline}, $old, 'valid full track imported via radio selection');
	my ($dep_index, $arr_index) = $journeys->get_route_indexes($get->());
	my @ridden = @$old[$dep_index .. $arr_index];
	my $partial_segment = '<trkseg>' . join('', map { qq{<trkpt lon="$_->[0]" lat="$_->[1]"/>} } @ridden) . '</trkseg>';
	$upload->($gpx->("<trk>$partial_segment</trk>"), {'upload-scope' => 'partial'});
	$t->status_is(302)->header_is(Location => '/journey/1');
	is_deeply($get->()->{polyline}, \@ridden, 'valid traveled segment imported via radio selection');

	$upload->($gpx->("<trk>$segment</trk>"), {'upload-full' => 1});
	$t->status_is(302)->header_is(Location => '/journey/1');
	is_deeply($get->()->{polyline}, $old, 'legacy full upload remains accepted');

	# Export and restore a corrected OSM track into a separate test account.
	# Use the actual command, not a second copy of the import implementation.
	my $restored = $get->();
	my $signature = Travelynx::Helper::OSMRoute::route_signature($restored,
		$journeys->get_route_indexes($restored));
	my $metadata = {router_version => 7, correction => {
		version => 1, route_signature => $signature,
		constraints => {0 => [['Essen Hbf', 8000098, {lat=>51.451,lon=>7.014}]]},
	}};
	$journeys->set_polyline(db => $db, uid => $uid, journey_id => 1,
		edited => $restored->{edited}, polyline => $old,
		from_eva => $restored->{from_eva}, to_eva => $restored->{to_eva},
		source => 'osm', source_metadata => $metadata);
	$t->get_ok('/account/export')->status_is(200);
	my $backup = $t->tx->res->json;
	my ($exported) = grep {$_->{journey_id} == 1} @{$backup->{journeys}};
	is($exported->{polyline_source}, 'osm', 'export includes OSM provenance');
	is_deeply($exported->{polyline_source_metadata},$metadata,'export includes correction metadata');
	is($exported->{polyline_destination_eva},$restored->{to_eva},'export includes destination');
	$backup->{journeys} = [$exported];
	my ($csv_fh,$csv_path) = tempfile(UNLINK => 1);
	print {$csv_fh} "name,id,lat,lon,backend,dbris,efa,iris,hafas,motis,extId\r\n";
	close $csv_fh;
	my ($json_fh,$json_path) = tempfile(UNLINK => 1);
	binmode $json_fh;
	print {$json_fh} encode_json($backup);
	close $json_fh;
	my $tx = $db->begin;
	my $target = $t->app->users->add(db=>$db, name=>'restore-test',
		email=>'restore-test@example.org', token=>'test-token', password=>'example-test-password');
	$t->app->users->verify_registration_token(db=>$db, uid=>$target,
		token=>'test-token', in_transaction=>1);
	$tx->commit;
	$t->app->start('import','journeys',$target,'restore-test',$csv_path,$json_path);
	my $copy = $t->app->users->get_export_data(uid=>$target)->{journeys};
	is(scalar @$copy,1,'restore creates exactly one selected test journey');
	is_deeply($copy->[0]{polyline},$old,'restored geometry is identical');
	is($copy->[0]{polyline_source},'osm','restored source stays OSM');
	is_deeply($copy->[0]{polyline_source_metadata},$metadata,'restored correction metadata identical');
	is($copy->[0]{polyline_destination_eva},$exported->{polyline_destination_eva},'restored destination retained');
	is($copy->[0]{checkout_ts},$exported->{checkout_ts},'checkout time retained');
	is($copy->[0]{distance_polyline},$exported->{distance_polyline},'restored distance matches');
	# The rest of the test suite uses the original user and journey IDs.
	$db->delete('journeys',{user_id=>$target});

}

# Offline cleanup against the real migrated, isolated test schema.
{
	my $db = $t->app->pg->db;
	my $entry = $db->select('journeys', '*', {id => 2})->hash;
	my $add_track = sub {
		my ($source) = @_;
		return $db->insert('polylines', {
			origin_eva => $entry->{checkin_station_id},
			destination_eva => $entry->{checkout_station_id},
			polyline => '[[8,52],[9,53]]',
			source => $source,
		}, {returning => 'id'})->hash->{id};
	};

	my $shared = $add_track->('osm');
	$db->update('journeys', {polyline_id => $shared}, {id => 1});
	$db->update('journeys', {polyline_id => $shared, cancelled => 1}, {id => 2});

	my $transit_only = $add_track->('osm');
	delete @{$entry}{qw(id edited distance_beeline distance_route distance_polyline)};
	$entry->{polyline_id} = $transit_only;
	$t->app->in_transit->add_from_journey(db => $db, journey => $entry);

	my $unused = $add_track->('osm');
	my $used_later = $add_track->('osm');
	my $gpx = $add_track->('gpx');
	my $backend = $add_track->('backend');
	my $track_exists = sub { $db->select('polylines', ['id'], {id => shift})->hash };
	my $report = sub { return {map {$_->{source} => $_} @{polyline_report($db)}} };

	my $before = $report->();
	ok($before->{osm}{unused} >= 2, 'report counts unused tracks');
	ok($track_exists->($unused), 'report leaves orphan untouched');
	$db->update('journeys', {polyline_id => $used_later}, {id => 3});
	my $expected = $report->()->{osm}{unused};

	# A conflicting writer must cause the entire prune transaction to abort.
	{
		my $other = $t->app->pg->db;
		my $hold = $other->begin;
		$other->query('lock table polylines in row exclusive mode');
		ok(!eval { prune_unused_osm($db); 1 }, 'conflicting writer aborts prune');
	}
	is($report->()->{osm}{unused}, $expected, 'failed prune did not delete anything');

	is(prune_unused_osm($db), $expected, 'prune removes only currently unused OSM tracks');
	ok(!$track_exists->($unused), 'orphan OSM track removed');
	ok($track_exists->($shared), 'shared and cancelled journey track retained');
	ok($track_exists->($transit_only), 'active checkin track retained');
	ok($track_exists->($used_later), 'track attached after report retained');
	ok($track_exists->($gpx), 'orphan GPX retained');
	ok($track_exists->($backend), 'orphan backend retained');
	is($db->select('journeys', 'count(*) as count')->hash->{count}, 3, 'all journeys retained');
	is($db->select('in_transit', 'count(*) as count')->hash->{count}, 1, 'active checkin retained');
	is(prune_unused_osm($db), 0, 'repeat prune is a no-op');
}

# Calendar boundaries, old cache entries and the statistics-only query:
# use a real isolated DB, including an archived journey before the year 2000.
{
	my $journeys = $t->app->journeys;
	my $db = $t->app->pg->db;
	my $dec = DateTime->new(time_zone => 'Europe/Berlin',
		year => 1999, month => 12, day => 31, hour => 23, minute => 59, second => 59);
	my $jan = $dec->clone->add(seconds => 1);
	my $feb = $jan->clone->add(months => 1);
	my $mar = $feb->clone->add(months => 1);
	my @ids;
	{
		my $tx = $db->begin;
		for my $start ($dec, $jan) {
			my $arrival = $start->clone->add(minutes => 25);
			my ($id, $err) = $journeys->add(
				db => $db, uid => $uid, backend_id => 1,
				dep_station => 'EMSTP', arr_station => 'EG',
				train_type => 'RE', train_no => '42', edited => 0,
				sched_departure => $start, rt_departure => $start,
				sched_arrival => $arrival, rt_arrival => $arrival,
				user_data => {time_quality => 'timetable'});
			is($err, undef, 'boundary journey added');
			ok($id, 'journey id assigned');
			push @ids, $id;
		}
		$tx->commit;
	}
	my @december = $journeys->get(uid => $uid, after => $dec->clone->truncate(to => 'month'), until => $jan);
	my @january = $journeys->get(uid => $uid, after => $jan, until => $feb);
	is_deeply([map {$_->{id}} @december], [$ids[0]], 'last second of year belongs to December');
	is_deeply([map {$_->{id}} @january], [$ids[1]], 'midnight belongs only to January');
	is($journeys->get_stats(uid => $uid, year => 1999)->{num_trains}, 1, 'old year included');
	$t->get_ok('/history')->status_is(200);
	is_deeply([map { $_->attr('href') } $t->tx->res->dom->find('.tlx-history-period-list a')->each],
		['/history/2018', '/history/2000', '/history/1999'], 'year list newest first');
	$t->text_is('.tlx-history-year-columns > span:nth-child(1)', 'Jahr')
		->text_is('.tlx-history-year-columns > span:nth-child(2)', 'Fahrten')
		->text_is('.tlx-history-year-columns > span:nth-child(3)', 'Strecke')
		->text_like('.tlx-history-years a[href="/history/1999"] .tlx-history-period-count', qr{^\s*1\s*$})
		->text_like('.tlx-history-years a[href="/history/1999"] .tlx-history-period-distance', qr{^[0-9]+ km$});
	$t->get_ok('/history/2000')->status_is(200)->element_exists_not('body.tlx-history-dashboard-page');
	is_deeply([map { $_->attr('href') } $t->tx->res->dom->find('.tlx-history-year-nav a')->each],
		['/history/2018', '/history/2000', '/history/1999'], 'year navigation newest first');
	$t->element_exists('.tlx-history-year-nav a[aria-current=page][href="/history/2000"]');

	# Period links use one read-only grouped query, not cached full statistics.
	# Deliberately change the session timezone and stored distances within an
	# uncommitted transaction to exercise local-midnight grouping and fallback.
	{
		my $tx = $db->begin;
		$db->query(q{set local time zone 'UTC'});
		is_deeply([$journeys->get_nav_years(uid=>$uid, db=>$db)],
			[[2018,2018],[2000,2000],[1999,1999]], 'year navigation independent of DB timezone');
		for my $month (1, '01') {
			my ($prev,$current,$next) = $journeys->get_nav_months(uid=>$uid, db=>$db, year=>2000, month=>$month);
			is($prev->[0], '1999/12', 'previous local month');
			is($current->[0], '2000/01', 'canonical January link');
			is($next->[0], '2018/10', 'next occupied month');
		}
		my @other_ranked = $journeys->get_ranked(uid=>-1, db=>$db, sort_by=>'delay_arr', sort=>'desc');
		is(scalar @other_ranked, 0, 'rankings do not expose another user');
		$db->query(q{delete from journey_stats where user_id = ?}, $uid);
		$db->query(q{update journeys set distance_polyline = 12500,
			distance_route = 10000, distance_beeline = 8000 where id = ?}, $ids[0]);
		$db->query(q{update journeys set distance_polyline = null,
			distance_route = 20500, distance_beeline = 15000 where id = ?}, $ids[1]);
		my %years = map { $_->[0] => $_->[2] } $journeys->get_years(uid => $uid, db => $db);
		is($years{1999}{num_trains}, 1, 'period summary counts previous local year');
		is($years{2000}{num_trains}, 1, 'period summary counts new local year');
		cmp_ok($years{1999}{km_route}, '==', 12.5, 'polyline distance wins');
		cmp_ok($years{2000}{km_route}, '==', 20.5, 'route distance fallback');
		my @months = $journeys->get_months_for_year(uid => $uid, db => $db, year => 2000);
		is(scalar @months, 12, 'all twelve month entries retained');
		is($months[0][0], '2000/01', 'January link retained');
		cmp_ok($months[0][2]{km_route}, '==', 20.5, 'January uses local calendar');
		ok(!defined $months[1][2], 'unvisited February remains disabled');
		$db->query(q{update journeys set distance_route = null where id = ?}, $ids[1]);
		@months = $journeys->get_months_for_year(uid => $uid, db => $db, year => 2000);
		cmp_ok($months[0][2]{km_route}, '==', 15, 'beeline fallback');
		$db->query(q{update journeys set distance_polyline = 0 where id = ?}, $ids[1]);
		@months = $journeys->get_months_for_year(uid => $uid, db => $db, year => 2000);
		cmp_ok($months[0][2]{km_route}, '==', 0, 'known zero distance does not fall back');
		$db->query(q{update journeys set distance_polyline = null, distance_beeline = null where id = ?}, $ids[1]);
		@months = $journeys->get_months_for_year(uid => $uid, db => $db, year => 2000);
		is($months[0][2]{num_trains}, 1, 'journey without distances still counts');
		cmp_ok($months[0][2]{km_route}, '==', 0, 'all missing distances sum to zero');
		$db->query(q{update journeys set cancelled = true, distance_polyline = 50000 where id = ?}, $ids[1]);
		@months = $journeys->get_months_for_year(uid => $uid, db => $db, year => 2000);
		is($months[0][2]{num_trains}, 0, 'cancelled-only month retains its period but no rides');
		cmp_ok($months[0][2]{km_route}, '==', 0, 'cancelled ride distance excluded');
		is(scalar($journeys->get_years(uid => -1, db => $db)), 0, 'unrelated user has no periods');
		is($db->query('select count(*) as count from journey_stats where user_id = ?', $uid)->hash->{count},
			0, 'period navigation does not populate the statistics cache');
		# Destruction of the uncommitted transaction restores all test data.
	}

	# SQL text and full JSON comparison flags must have identical semantics.
	{
		my $tx = $db->begin;
		$db->query(q{update journeys set user_data = '{"time_quality":"actual","time_comparison":{"dep":false,"arr":false}}'::jsonb where id = ?}, $ids[1]);
		my $fast = $journeys->compute_stats($journeys->get_stat_entries($db, $uid, $jan, $feb));
		my $full = $journeys->compute_stats($journeys->get(uid => $uid, db => $db, after => $jan, until => $feb, verbose => 1));
		is($fast->{num_delay_both}, 0, 'SQL false flags are not punctuality evidence');
		is($full->{num_delay_both}, $fast->{num_delay_both}, 'SQL and full history have the same comparison evidence');
		my $j = $journeys->get_single(uid => $uid, db => $db, journey_id => $ids[1]);
		is($j->{user_data}{time_quality}, 'actual', 'fixture change visible inside test transaction');
	}

	is($journeys->get_stats(uid => $uid, year => 2000, month => 1)->{num_trains}, 1, 'January counted once');
	my $all = $journeys->get_stats(uid => $uid);
	my $reference = $journeys->compute_stats($journeys->get(uid => $uid, verbose => 1));
	is($all->{num_trains}, $reference->{num_trains}, 'fast statistics match full history including 1999');
	is($all->{min_travel_real}, $reference->{min_travel_real}, 'fast and full durations agree');
	cmp_ok(abs($all->{km_route} - $reference->{km_route}), '<', 0.00001, 'fast and full distance sums agree');
	$db->query(q{update journey_stats set data = '{"num_trains":999}'::jsonb
		where user_id = ? and year = 1999 and month = 0}, $uid);
	is($journeys->get_stats(uid => $uid, year => 1999)->{num_trains}, 1, 'obsolete cache replaced on demand');
	# HTML summary projections keep the UI/search fields but not the bulky
	# route or unrelated metadata. JSON consumers retain the full contract.
	my @full_rows = $journeys->get(uid => $uid, db => $db, verbose => 1);
	my @review_rows = $journeys->get(uid => $uid, db => $db, summary => 'review');
	is_deeply($journeys->compute_stats(@review_rows),
		$journeys->compute_stats(@full_rows), 'compact review statistics identical to full query');
	is_deeply($journeys->compute_review($reference, 2018, @review_rows),
		$journeys->compute_review($reference, 2018, @full_rows),
		'compact review retains all calculated rankings and messages');
	my @html_rows = $journeys->get(uid => $uid, db => $db, summary => 'history', with_datetime => 1);
	is(scalar @html_rows, scalar @full_rows, 'HTML projection preserves ride count');
	ok(!defined $html_rows[0]{route} && !defined $html_rows[0]{messages}, 'HTML list omits large fields');
	is($html_rows[0]{from_name}, $full_rows[0]{from_name}, 'HTML still has station names');
	is($html_rows[0]{rt_departure}->epoch, $full_rows[0]{rt_dep_ts}, 'HTML keeps local departure');
	$t->get_ok('/history/2018' => {Accept => 'application/json'})->status_is(200)
		->json_has('/journeys/0/route')->json_has('/journeys/0/messages')
		->json_has('/journeys/0/user_data/comment')->json_has('/statistics/num_trains');
	$t->get_ok('/history/2018/10' => {Accept => 'application/json'})->status_is(200)
		->json_has('/journeys/0/route')->json_has('/journeys/0/messages');
	$t->get_ok('/history/1999/review')->status_is(200)
		->element_exists('.tlx-review-header')
		->element_exists('.tlx-review-months a[href="/history/1999/12"]')
		->element_exists('.tlx-review-record')
		->element_exists_not('.carousel');
	$t->get_ok('/history/1999/review')->status_is(200)->content_like(qr{Keine belastbaren Verspätungsdaten vorhanden});
	$t->get_ok('/history/map?filter_from=invalid')->status_is(400);
	$t->get_ok('/history/map?filter_from=2000-02-01&filter_to=1999-12-31')->status_is(400);
	$t->get_ok('/history/map?filter_from=1999-12-31&filter_to=1999-12-31&route_type=beeline&include_manual=1')->status_is(200);

	# Warm both periods, then edit all four dates and a comment at once.
	is($journeys->get_stats(uid => $uid, year => 1999, month => 12)->{num_trains}, 1);
	is($journeys->get_stats(uid => $uid, year => 2000, month => 2)->{num_trains}, 0);
	my $arrival = $feb->clone->add(minutes => 25);
	is($journeys->update(uid => $uid, id => $ids[0],
		sched_departure => $feb, rt_departure => $feb,
		sched_arrival => $arrival, rt_arrival => $arrival, comment => 'moved'), undef,
		'combined edit succeeds');
	is($journeys->get_stats(uid => $uid, year => 1999, month => 12)->{num_trains}, 0, 'old month invalidated');
	is($journeys->get_stats(uid => $uid, year => 1999)->{num_trains}, 0, 'old year invalidated');
	is($journeys->get_stats(uid => $uid, year => 2000, month => 2)->{num_trains}, 1, 'new month invalidated');
	is($journeys->get_stats(uid => $uid, year => 2000)->{num_trains}, 2, 'new year contains both journeys');
	is($journeys->get_stats(uid => $uid)->{num_trains}, $all->{num_trains}, 'all-time count unchanged by move');
	my $edited = $journeys->get_single(uid => $uid, journey_id => $ids[0]);
	is($edited->{edited} & 0x0303, 0x0303, 'all four edit bits retained');
	is($edited->{user_data}{comment}, 'moved', 'comment saved with dates');
}

# Optional representative large-archive benchmark, never on a production
# database. These synthetic journeys only exist in the isolated test
# schema and uncommitted transaction. No fragile timing assertions.
if ($ENV{TRAVELYNX_HISTORY_BENCHMARK}) {
	my $db = $t->app->pg->db;
	my $tx = $db->begin;
	my $seed = $db->select('journeys', 'id', {user_id=>$uid, cancelled=>0}, {limit=>1})->hash->{id};
	$db->query(q{
		insert into journeys (user_id, train_type, train_line, train_no, train_id,
			checkin_station_id, checkout_station_id, checkin_time, checkout_time,
			sched_departure, real_departure, sched_arrival, real_arrival,
			cancelled, edited, backend_id, route, messages, user_data,
			distance_beeline, distance_route, distance_polyline)
		select j.user_id, j.train_type, j.train_line, j.train_no, j.train_id,
			j.checkin_station_id, j.checkout_station_id, s.dep, s.dep + interval '30 minutes',
			s.dep, s.dep, s.dep + interval '30 minutes', s.dep + interval '30 minutes',
			false, j.edited, j.backend_id,
			(select jsonb_agg(jsonb_build_array('Synthetic station ' || n, n,
				jsonb_build_object('lat', 52.3, 'lon', 8.6))) from generate_series(1,30) n),
			j.messages, jsonb_build_object('time_quality','timetable','comment',repeat('x',4096)),
			30000, 35000, null
		from journeys j cross join (
			select timestamptz '2017-01-01 01:00:00+01' + n * interval '1 hour' as dep
			from generate_series(0,4999) n
		) s where j.id = ?
	}, $seed);
	my $after = DateTime->new(year=>2017,month=>1,day=>1,time_zone=>'Europe/Berlin');
	my $until = $after->clone->add(years=>1);
	my %opt = (db=>$db, uid=>$uid, after=>$after, until=>$until, with_datetime=>1);
	for my $summary (undef, 'history') {
		my $start = time;
		my @rows = $t->app->journeys->get(%opt, summary=>$summary);
		diag(sprintf('5000-ride history (%s): %.3f s; %d records with route JSON',
			$summary // 'full', time-$start, scalar grep {defined $_->{route}} @rows));
		is(scalar @rows, 5000, 'benchmark returns all 5000 rides');
		is(scalar(grep {defined $_->{route}} @rows), $summary ? 0 : 5000,
			'large archive projection');
	}
}

$t->app->pg->db->query('drop schema travelynx_test_11 cascade');
done_testing();
