#!/usr/bin/env perl

# Copyright (C) 2020 Birte Kristina Friesel <derf@finalrewind.org>
#
# SPDX-License-Identifier: MIT

use Mojo::Base -strict;

# Tests journey entry and statistics

use Test::More;
use Test::Mojo;

# Include application
use FindBin;
require "$FindBin::Bin/../index.pl";

use DateTime;
use utf8;

my $t = Test::Mojo->new('Travelynx');

$t->ua->on( start => sub { $_[1]->req->headers->accept_language('de-DE') } );

if ( not $t->app->config->{db} ) {
	plan( skip_all => 'No database configured' );
}

my $reg_link = $t->app->config->{registration}{link};

$t->app->pg->db->query('drop schema if exists travelynx_test_12 cascade');
$t->app->pg->db->query('create schema travelynx_test_12');
$t->app->pg->db->query('set search_path to travelynx_test_12');
$t->app->pg->on(
	connection => sub {
		my ( $pg, $dbh ) = @_;
		$dbh->do('set search_path to travelynx_test_12');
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

my ( $success, $error ) = $t->app->journeys->add(
	db              => $t->app->pg->db,
	uid             => $uid,
	backend_id      => 1,
	dep_station     => 'Münster(Westf)Hbf',
	arr_station     => 'Gelsenkirchen Hbf',
	sched_departure => DateTime->new(
		year      => 2018,
		month     => 10,
		day       => 16,
		hour      => 17,
		minute    => 36,
		time_zone => 'Europe/Berlin'
	),
	rt_departure => DateTime->new(
		year      => 2018,
		month     => 10,
		day       => 16,
		hour      => 17,
		minute    => 36,
		time_zone => 'Europe/Berlin'
	),
	sched_arrival => DateTime->new(
		year      => 2018,
		month     => 10,
		day       => 16,
		hour      => 18,
		minute    => 34,
		time_zone => 'Europe/Berlin'
	),
	rt_arrival => DateTime->new(
		year      => 2018,
		month     => 10,
		day       => 16,
		hour      => 18,
		minute    => 34,
		time_zone => 'Europe/Berlin'
	),
	cancelled  => 0,
	train_type => 'RE',
	train_line => '42',
	train_no   => '11238',
	comment    => 'Original comment'
);

ok( $success, "journeys->add" );
is( $error, undef, "journeys->add" );

# The home page preserves station shortcuts and links to the ridden journey.
$t->get_ok('/')->status_is(200)
  ->text_is('#status-search-title', 'Abfahrten suchen')
  ->text_is('#status-history-title', 'Letzte Fahrten')
  ->text_is('.tlx-status-date', '16.10.2018')
  ->text_is('.tlx-status-train', 'RE 42')
  ->text_is('.tlx-status-origin strong', 'Münster(Westf)Hbf')
  ->text_is('.tlx-status-destination strong', 'Gelsenkirchen Hbf')
  ->element_exists('a.tlx-status-ride[href="/journey/1"]')
  ->text_like('a.tlx-status-station .tlx-status-station-name strong', qr{Gelsenkirchen Hbf})
  ->element_exists_not('.tlx-status-delay');

# Direct full exports include existing journey data for the signed-in user.
$t->get_ok('/account/export')->status_is(200)
  ->json_is('/account/id', $uid)
  ->json_hasnt('/account/password')
  ->json_is('/journeys/0/journey_id', 1)
  ->json_is('/journeys/0/user_id', $uid)
  ->json_is('/journeys/0/train_no', '11238');

# The day link appears in both ordinary history views, not in public
# profiles. The existing station-only fallback also supports day exports.
for my $path ('/history/2018', '/history/2018/10') {
	$t->get_ok($path)->status_is(200)
	  ->element_exists('li.history-date-change a[href="/history/day/2018-10-16.gpx"]');
}
$t->get_ok('/history/day/2018-10-16.gpx')->status_is(200)
  ->content_like(qr{der Streckenverlauf})
  ->element_exists('a[href="/history/day/2018-10-16.gpx?allow_station_only=1"]');
$t->get_ok('/history/day/2018-10-16.gpx?allow_station_only=1')->status_is(200)
  ->header_like('Content-Type' => qr{application/gpx\+xml})
  ->header_like('Content-Disposition' => qr/Fahrten - 16\.10\.2018\.gpx/)
  ->content_like(qr{2018-10-16T15:36:00Z})
  ->content_like(qr{2018-10-16T16:34:00Z});


$t->get_ok('/journey/1')
  ->status_is(200)
  ->content_like(qr{M.nster\(Westf\)Hbf})
  ->content_like(qr{Gelsenkirchen Hbf})
  ->content_like(qr{RE 11238})
  ->text_like('#tlx-journey-title span', qr{\A\s*\(Linie 42\)\s*\z})
  ->content_like(qr{..:36})
  ->content_like(qr{..:34})
  ->content_like(qr{ca[.] 62 km})
  ->content_like(qr{Luftlinie: 62 km})
  ->content_like(qr{64 km/h})
  ->content_like(qr{Original comment})
  ->content_like(qr{Daten wurden manuell eingetragen});

$t->post_ok(
	'/journey/edit' => form => {
		action     => 'edit',
		journey_id => 1,
	}
);

$t->status_is(200)
  ->content_like(qr{M.nster\(Westf\)Hbf})
  ->content_like(qr{Gelsenkirchen Hbf})
  ->content_like(qr{RE 11238})
  ->text_like('.tlx-edit-train strong', qr{RE\s+11238\s+\(Linie\s+42\)})
  ->element_exists('a[data-navigation-back][href="/journey/1"]')
  ->content_like(qr{16.10.2018 ..:36})
  ->content_like(qr{16.10.2018 ..:34})
  ->content_like(qr{Original comment});

$csrf_token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');

$t->post_ok('/journey/edit' => form => {
	action => 'save', journey_id => 1, comment => 'missing csrf'
})->status_is(400);
$t->post_ok('/journey/edit' => form => {
	action => 'save', journey_id => 1, comment => 'invalid csrf', csrf_token => 'invalid'
})->status_is(400);
$t->get_ok('/journey/1')->status_is(200)->content_like(qr{Original comment});
$t->post_ok('/journey/edit' => form => {
	action => 'edit', journey_id => '999999999999'
})->status_is(404);
$t->get_ok('/polyline/1.gpx')->status_is(200)
	->header_is('Cache-Control' => 'private, no-store');
$t->get_ok('/polyline/1.json')->status_is(200)
	->header_is('Cache-Control' => 'private, no-store');

$t->post_ok(
	'/journey/edit' => form => {
		action          => 'save',
		journey_id      => 1,
		csrf_token      => $csrf_token,
		from_name       => 'Münster(Westf)Hbf',
		to_name         => 'Gelsenkirchen Hbf',
		sched_departure => '16.10.2018 17:36',
		rt_departure    => '16.10.2018 17:36',
		sched_arrival   => '16.10.2018 18:34',
		rt_arrival      => '16.10.2018 18:34',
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
  ->content_like(qr{Original comment})
  ->content_like(qr{Daten wurden manuell eingetragen});

$t->post_ok(
	'/journey/edit' => form => {
		action     => 'edit',
		journey_id => 1,
	}
);

$t->status_is(200)
  ->content_like(qr{M.nster\(Westf\)Hbf})
  ->content_like(qr{Gelsenkirchen Hbf})
  ->content_like(qr{RE 11238})
  ->content_like(qr{Linie 42})
  ->content_like(qr{16.10.2018 ..:36})
  ->content_like(qr{16.10.2018 ..:34})
  ->content_like(qr{Original comment});

$csrf_token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');

$t->post_ok(
	'/journey/edit' => form => {
		action          => 'save',
		journey_id      => 1,
		csrf_token      => $csrf_token,
		from_name       => 'Münster(Westf)Hbf',
		to_name         => 'Gelsenkirchen Hbf',
		sched_departure => '16.10.2018 17:36',
		rt_departure    => '16.10.2018 17:42',
		sched_arrival   => '16.10.2018 18:34',
		rt_arrival      => '16.10.2018 18:33',
	}
);

$t->status_is(302)->header_is( location => '/journey/1' );

$t->get_ok('/journey/1')
  ->status_is(200)
  ->content_like(qr{M.nster\(Westf\)Hbf})
  ->content_like(qr{Gelsenkirchen Hbf})
  ->content_like(qr{RE 11238})
  ->content_like(qr{Linie 42})
  ->content_like(qr{..:42 \s*\n*\s* \(\+6, \s*Plan: \s*\n*\s* ..:36\)}mx)
  ->content_like(qr{..:33 \s*\n*\s* \( -1, \s*Plan: \s*\n*\s* ..:34\)}mx)
  ->content_like(qr{ca[.] 62 km})
  ->content_like(qr{Luftlinie: 62 km})
  ->content_like(qr{73 km/h})
  ->content_like(qr{Original comment})
  ->content_like(qr{Daten wurden manuell eingetragen});

# Timestamped endpoint names must not be duplicated at manual creation.
{
	my $db = $t->app->pg->db;
	my $tx = $db->begin;
	my $dep = DateTime->new(year => 2020, month => 1, day => 1,
		hour => 12, time_zone => 'Europe/Berlin');
	my $arr = $dep->clone->add(hours => 1);
	my ($id, $err) = $t->app->journeys->add(
		db => $db, uid => $uid, backend_id => 1,
		dep_station => 'Münster(Westf)Hbf', arr_station => 'Gelsenkirchen Hbf',
		train_type => 'RE', train_no => '1', sched_departure => $dep, rt_departure => $dep,
		sched_arrival => $arr, rt_arrival => $arr, user_data => {time_quality => 'timetable'},
		route => ['Münster(Westf)Hbf @ 01.01.2020 12:00', 'Gelsenkirchen Hbf @ 01.01.2020 13:00'],
	);
	is($err, undef, 'timestamped manual endpoints accepted');
	ok($id, 'journey added');
	my $j = $t->app->journeys->get_single(db => $db, uid => $uid, journey_id => $id);
	is(scalar @{$j->{route}}, 2, 'resolved endpoints not duplicated');
	my @route = @{$j->{route}};
	my @points = map { [$_->[2]{lon}, $_->[2]{lat}, $_->[1]] } @route;
	$t->app->journeys->set_polyline(db => $db, uid => $uid, journey_id => $id,
		edited => $j->{edited}, polyline => \@points, from_eva => $j->{from_eva},
		to_eva => $j->{to_eva}, source => 'osm');
	my $track = $db->select('journeys', ['polyline_id','distance_polyline'], {id => $id})->hash;
	my $new_dep = $dep->clone->add(minutes => 5);
	is($t->app->journeys->update(db => $db, uid => $uid, id => $id,
		sched_departure => $new_dep), undef, 'planned time correction succeeds');
	$j = $t->app->journeys->get_single(db => $db, uid => $uid, journey_id => $id);
	is($j->{rt_dep_ts}, $new_dep->epoch, 'copied departure updated');
	is_deeply($db->select('journeys', ['polyline_id','distance_polyline'], {id => $id})->hash,
		$track, 'matching OSM geometry and distance retained');
	is_deeply([$t->app->journeys->get_route_indexes($j)], [0,1], 'edited time still selects correct section');
	like($t->app->journeys->update(db => $db, uid => $uid, id => $id,
		route => [reverse map { $_->[0] } @route]), qr{Fahrtrichtung}, 'reversed route rejected');
	is_deeply($db->select('journeys', ['polyline_id','distance_polyline'], {id => $id})->hash,
		$track, 'invalid route does not modify track');
	undef $tx; # An uncommitted Mojo::Pg transaction rolls back on destruction.
	ok(!$db->select('journeys', ['id'], {id => $id})->hash, 'test journey rolled back');
}

# Browser form keeps invalid input available for correction, and the old
# journey remains unchanged after rollback of the complete transaction.
$t->post_ok('/journey/edit' => form => {action => 'edit', journey_id => 1})->status_is(200)
	->element_exists('select[name=time_quality]');
$csrf_token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
my $before_invalid_edit = $t->app->pg->db->select('journeys', '*',
	{id => 1, user_id => $uid})->hash;
$t->post_ok('/journey/edit' => form => {
	action => 'save', journey_id => 1, csrf_token => $csrf_token,
	sched_departure => '16.10.2018 19:00', comment => 'Do not save',
})->status_is(400)->content_like(qr{Ungültige Eingabe});
is($t->tx->res->dom->at('input[name=comment]')->attr('value'), 'Do not save',
	'invalid form retains entered comment');
is_deeply($t->app->pg->db->select('journeys', '*',
	{id => 1, user_id => $uid})->hash, $before_invalid_edit, 'invalid edit rolled back');
$t->get_ok('/journey/1')->status_is(200)->content_like(qr{Original comment})
	->content_unlike(qr{Do not save});

# Keep the source journey across GET, POST and the backend selector.
for my $source (qw(connect_from repeat_from)) {
	my $entry = "/journey/add?$source=1";
	$t->get_ok($entry)->status_is(200)
		->element_exists('a[data-navigation-back][href="/journey/1"]')
		->element_exists("input[type=hidden][name=$source][value='1']");
	my $form_csrf = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
	my $backend_url = $t->tx->res->dom->at('.tlx-manual-backend a')->attr('href');
	$t->get_ok($backend_url)->status_is(200)
		->element_exists("a[data-navigation-back][href='$entry']");
	$t->post_ok('/journey/add' => form => {
		csrf_token => $form_csrf, $source => 1,
		action => 'save_template', template_name => '',
	})->status_is(200)
		->element_exists('a[data-navigation-back][href="/journey/1"]')
		->element_exists("input[type=hidden][name=$source][value='1']")
		->element_exists('details.tlx-manual-template-save[open]');
	$t->post_ok('/journey/add' => form => {
		csrf_token => $form_csrf, $source => 1, action => 'save_template',
		template_name => "Navigation test $source", train => 'RE 42 11238',
		dep_station => 'EMSTP', arr_station => 'EG',
	})->status_is(200)
		->element_exists('a[data-navigation-back][href="/journey/1"]')
		->element_exists("input[type=hidden][name=$source][value='1']")
		->element_exists('.tlx-manual-template[data-train="RE 42 11238"][data-dep=EMSTP][data-arr=EG]')
		->element_exists('details.tlx-manual-template-save:not([open])');
}
$t->get_ok('/journey/add?connect_from=invalid')->status_is(200)
	->element_exists('a[data-navigation-back][href="/"]')
	->element_exists_not('input[name=connect_from]');
$t->get_ok('/journey/add')->status_is(200)
	->element_exists('a[data-navigation-back][href="/"]');

# The add form also inserts and calculates distances before sanity checking.
# A rejected multi-day input must never leave a new journey behind.
$t->get_ok('/journey/add')->status_is(200);
$csrf_token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
my $count_before = $t->app->pg->db->select('journeys', 'count(*) as count',
	{user_id => $uid})->hash->{count};
$t->post_ok('/journey/add' => form => {
	action => 'save', csrf_token => $csrf_token,
	train => 'RE 42', dep_station => 'EMSTP', arr_station => 'EG',
	sched_departure => '2018-10-20T12:00', sched_arrival => '2018-10-24T12:00',
	time_quality => 'timetable', comment => 'Do not save',
})->status_is(400)->content_like(qr{Die Fahrt ist länger als drei Tage});
is($t->app->pg->db->select('journeys', 'count(*) as count',
	{user_id => $uid})->hash->{count}, $count_before, 'invalid add rolled back');
is($t->tx->res->dom->at('textarea[name=comment]')->text, 'Do not save',
	'invalid add retains the comment');

$t->app->pg->db->query('drop schema travelynx_test_12 cascade');
done_testing();
