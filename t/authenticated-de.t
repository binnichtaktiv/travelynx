#!/usr/bin/env perl

# Copyright (C) 2025 Birte Kristina Friesel <derf@finalrewind.org>
#
# SPDX-License-Identifier: MIT

use Mojo::Base -strict;

use Test::More;
use Test::Mojo;
use Mojo::Promise;
use File::Temp qw(tempfile tempdir);
use File::Path qw(make_path);

# Include application
use FindBin;
require "$FindBin::Bin/../index.pl";

my $t = Test::Mojo->new('Travelynx');

$t->ua->on( start => sub { $_[1]->req->headers->accept_language('de-DE') } );

if ( not $t->app->config->{db} ) {
	plan( skip_all => 'No database configured' );
}

my $reg_link = $t->app->config->{registration}{link};

# Account boilerplate

$t->app->pg->db->query('drop schema if exists travelynx_test_auth_de cascade');
$t->app->pg->db->query('create schema travelynx_test_auth_de');
$t->app->pg->db->query('set search_path to travelynx_test_auth_de');
$t->app->pg->on(
	connection => sub {
		my ( $pg, $dbh ) = @_;
		$dbh->do('set search_path to travelynx_test_auth_de');
	}
);

$t->app->config->{mail}->{disabled} = 1;

$ENV{__TRAVELYNX_TEST_MINI_IRIS} = 1;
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

# Private day exports must not be accessible before login.
$t->get_ok('/history/day/2018-10-16.gpx')->status_is(401);
$t->get_ok('/history/reconstruct/status')->status_is(401);
for my $path ('/account/export', '/account/download-export') {
	$t->get_ok($path)->status_is(401);
}
$t->post_ok('/account/export' => form => {action => 'export'})->status_is(401);

# A legacy file must not be served even when it exists in a static directory.
{
	my $root = tempdir(CLEANUP => 1);
	make_path("$root/tmp");
	open my $fh, '>', "$root/tmp/export-test.json" or die $!;
	print {$fh} '{"test":"legacy export"}';
	close $fh or die $!;
	unshift @{$t->app->static->paths}, $root;
	ok($t->app->static->file('tmp/export-test.json'), 'static fixture exists');
	for my $path ('/tmp/export-test.json', '/%74mp/export-test.json',
		'/tmp%2Fexport-test.json') {
		$t->get_ok($path)->status_is(404)->content_unlike(qr{legacy export});
	}
	shift @{$t->app->static->paths};
}

# Successful login
$t->post_ok(
	'/login' => form => {
		csrf_token => $csrf_token,
		user       => 'someone',
		password   => 'foofoofoo',
	}
);
$t->status_is(302)->header_is( location => '/' );

# Actual Test

$t->get_ok('/account')->status_is(200);
$t->text_like( 'a[href="/p/someone"]' => qr{Öffentliches Profil} );
$t->text_like( 'a[href="/api"]'       => qr{Dokumentation} );
$t->text_is('#account-personal-heading', 'Profil & Anmeldung')
	->text_is('#account-preferences-heading', 'Fahrten & Einstellungen')
	->element_exists('a.tlx-account-setting[href="/account/password"]')
	->element_exists('a.tlx-account-setting[href="/account/privacy"]')
	->element_exists('a.tlx-account-setting[href="/account/select_backend?redirect_to=/account"]')
	->element_exists('form[action="/delete"] input[type=password][autocomplete="current-password"]')
	->element_exists('form[action="/logout"] input[name=csrf_token]')
	->element_exists('form[action="/account/export"] input[name=csrf_token]');

{
	my $dom = $t->tx->res->dom;
	my @types = map { $_->attr('value') } $dom->find('form[action="/set_token"] input[name=token]')->each;
	is_deeply(\@types, [qw(status travel import)], 'all supported token types have their own form');
	is($dom->find('form[action="/set_token"] button[value=delete][disabled]')->size, 3,
		'unset API tokens cannot be deleted from the UI');
	my $token_csrf = $dom->at('form[action="/set_token"] input[name=csrf_token]')->attr('value');
	$t->post_ok('/set_token' => form => {token => 'status', action => 'generate'})->status_is(400);
	$t->post_ok('/set_token' => form => {
		token => 'status', action => 'generate', csrf_token => $token_csrf,
	})->status_is(302)->header_is(Location => '/account');
	$t->get_ok('/account')->status_is(200)
		->element_exists('.tlx-account-token-details:not([open])')
		->text_like('.tlx-account-token-details summary', qr{Token anzeigen});
	my $status_token = $t->app->users->get_api_token(uid => $uid)->{status};
	ok($status_token, 'API token generated');
	$t->text_is('.tlx-account-token-value', $uid . '-' . $status_token);
	is($t->tx->res->dom->find('form[action="/set_token"] button[value=delete][disabled]')->size, 2,
		'only configured token has an enabled delete action');
	$token_csrf = $t->tx->res->dom->at('form[action="/set_token"] input[name=csrf_token]')->attr('value');
	$t->post_ok('/set_token' => form => {
		token => 'status', action => 'delete', csrf_token => $token_csrf,
	})->status_is(302)->header_is(Location => '/account');
	$t->get_ok('/account')->status_is(200)->element_exists_not('.tlx-account-token-details');
	ok(!$t->app->users->get_api_token(uid => $uid)->{status}, 'API token revoked');
}
# English account preference overrides the German browser language.
$t->get_ok('/account/language')->status_is(200)
	->element_exists('input[name=language][value="de-DE"]')
	->element_exists('input[name=language][value="en-US"]')
	->element_exists('input[name=language][value="none"]')
	->element_exists('a[data-navigation-back][href="/account"]');
is($t->tx->res->dom->find('input[name=language]')->size, 3, 'only supported language choices');
my $language_csrf = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
$t->post_ok('/account/language' => form => {
	csrf_token => $language_csrf, action => 'save', language => 'en-US'
})->status_is(302);
$t->get_ok('/account')->status_is(200)
	->element_exists_not('body.tlx-history-dashboard-page')
	->element_exists('html[lang="en-US"]')
	->text_is('#account-personal-heading', 'Profile & sign-in')
	->text_is('#account-preferences-heading', 'Journeys & preferences')
	->text_like('a[href="/p/someone"]' => qr{Public profile})
	->text_like('a[href="/history"]' => qr{Journeys})
	->content_like(qr{Data export})
	->content_unlike(qr{Öffentliches Profil|Datenexport});
$t->get_ok('/')->status_is(200)
	->text_is('#status-search-title', 'Find departures')
	->text_is('.tlx-status-empty', 'No journeys recorded yet.')
	->element_exists('form[action="/list_departures"][method=post] input#station.autocomplete')
	->element_exists('form[action="/list_departures"] button[name=action][value=departures]')
	->element_exists('.geolocation[data-backend] > button.request')
	->element_exists('a.tlx-status-backend-link[href="/account/select_backend?redirect_to=/"]')
	->element_exists_not('.tlx-status-recent-stations');
$t->get_ok('/history')->status_is(200)
	->element_exists('body.tlx-history-dashboard-page')
	->text_is('#history-years-title', 'Yearly overview')
	->text_is('#history-reconstruction-title', 'Reconstruct journey tracks')
	->text_is('#history-export-title', 'Data export')
	->text_is('.tlx-history-empty', 'No journeys recorded yet.')
	->element_exists_not('.tlx-history-years .tlx-history-period-list')
	->element_exists('#osm-job-status[data-status=none]');
$t->get_ok('/account/select_backend')->status_is(200)
	->text_is('a[data-navigation-back]', 'Back')
	->text_is('#active-backend-label', 'Active backend')
	->text_like('button[name=backend]' => qr{Select});
$t->get_ok('/journey/add')->status_is(200)
	->content_like(qr{Add journey manually});
$t->get_ok('/account/language')->status_is(200);
$language_csrf = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
$t->post_ok('/account/language' => form => {
	csrf_token => $language_csrf, action => 'save', language => 'de-DE'
})->status_is(302);
$t->get_ok('/account')->status_is(200)->element_exists('html[lang="de-DE"]');

my $pool = $t->app->pg;
my $listeners = scalar @{ $pool->subscribers('connection') };
$t->app->pg for 1 .. 5;
is(scalar @{ $pool->subscribers('connection') }, $listeners, 'pg helper does not accumulate connection callbacks');
my $export_csrf = $t->tx->res->dom
  ->at('form[action="/account/export"] input[name=csrf_token]')->attr('value');

$t->post_ok('/account/export' => form => {action => 'export'})->status_is(400);

# IRIS can resolve its promise even when the response object reports an error.
{
	package Local::FailedIRIS;
	sub errstr { 'request timeout' }
}
{
	no warnings qw(redefine once);
	local *Travel::Status::DE::IRIS::new_p = sub {
		Mojo::Promise->resolve(bless {}, 'Local::FailedIRIS');
	};
	my @error;
	$t->app->iris->get_departures_p(station => 8000001)
	  ->catch(sub { @error = @_; return; })->wait;
	is($error[0], 'request timeout', 'resolved IRIS failure becomes a rejection');
	is($error[1]{errstr}, 'request timeout', 'IRIS error context retained');
}

# Rejections may have just one argument. Do not lose the original error
# (or leave the separate checkin promise pending) when no metadata is present.
{
	no warnings qw(redefine once);
	local *Travelynx::Helper::IRIS::get_departures_p = sub {
		Mojo::Promise->reject('connection refused');
	};
	my @error;
	$t->app->checkin_p(uid => $uid, station => 8000001, train_id => 'fixture')
	  ->catch(sub { @error = @_; return; })->wait;
	is($error[0], 'connection refused', 'checkin handles rejection without error metadata');
	ok(!$t->app->pg->db->select('in_transit', ['user_id'], {user_id => $uid})->hash,
		'failed checkin creates no active journey');
}

# The providers are mocked completely: no live service, no real journey.
# A rejected or malformed response must finish the browser request without
# leaking raw provider details, and subsequent pages must still work.
{
	no warnings qw(redefine once);
	my $sensitive = 'fixture-provider-credential';
	local *Travelynx::Helper::IRIS::get_departures_p = sub {
		Mojo::Promise->resolve({results => [], errstr => "request timeout $sensitive"});
	};
	local *Travelynx::Helper::HAFAS::get_departures_p = sub {
		Mojo::Promise->reject("HTTP 503 $sensitive", 'unexpected status value');
	};
	local *Travelynx::Helper::DBRIS::get_departures_p = sub {
		die "connection refused $sensitive";
	};
	local *Travelynx::Helper::EFA::get_departures_p = sub {
		Mojo::Promise->reject("HTTP 429 $sensitive", {});
	};
	local *Travelynx::Helper::MOTIS::get_departures_p = sub {
		Mojo::Promise->reject("invalid JSON $sensitive");
	};
	local *Travelynx::Helper::DBRIS::get_station_id_p = sub {Mojo::Promise->reject('timeout')};
	local *Travelynx::Helper::MOTIS::get_station_by_query_p = sub {Mojo::Promise->reject('timeout')};

	for my $case (
		['/s/8000100', 504],
		['/s/8000100?hafas=DB', 502],
		['/s/A=1%40L=8000100%40?dbris=DB', 502],
		['/s/8000100?efa=VRR', 502],
		['/s/de_8000100?motis=transitous', 502],
		['/s/Unknown?dbris=DB', 504],
		['/s/Unknown?motis=transitous', 504],
	) {
		$t->get_ok($case->[0])->status_is($case->[1])->content_unlike(qr/fixture-provider-credential/);
	}
	$t->get_ok('/account')->status_is(200);
}

# Even old pending export state cannot block a fresh direct download.
$t->app->pg->db->update('users', {export_requested => 1}, {id => $uid});
for my $path ('/account/export?uid=-1', '/account/download-export') {
	$t->get_ok($path)->status_is(200)
	  ->header_is('Cache-Control' => 'private, no-store')
	  ->header_like('Content-Disposition' => qr{attachment; filename="travelynx-export-someone-\d{8}\.json"})
	  ->json_is('/account/id', $uid)
	  ->json_is('/account/name', 'someone')
	  ->json_hasnt('/account/password')
	  ->json_is('/journeys', [])
	  ->json_is('/in_transit', []);
	ok(@{$t->tx->res->json->{backends}}, 'migration backend metadata retained');
}
$t->post_ok('/account/export' => form => {
	csrf_token => $export_csrf, action => 'export', uid => -1
})->status_is(200)
  ->header_is('Cache-Control' => 'private, no-store')
  ->json_is('/account/id', $uid)
  ->json_hasnt('/account/password');
$t->app->pg->db->update('users', {export_requested => undef}, {id => $uid});

for my $subpage (qw(privacy social profile insight language)) {
	$t->get_ok("/account/${subpage}")->status_is(200)
		->element_exists('a[data-navigation-back][href="/account"]')
		->element_exists('form.tlx-form-card input[name=csrf_token]');
	$t->text_like( 'button' => qr{Speichern} );
}

$t->get_ok('/account/insight')->status_is(200)
	->element_exists('label.tlx-choice input[name=on_departure][type=checkbox]')
	->element_exists('label.tlx-choice input[name=on_arrival][type=checkbox]')
	->element_exists('label.tlx-choice span small');
$t->get_ok('/account/select_backend?redirect_to=/')->status_is(200)
	->element_exists('a[data-navigation-back][href="/"]');
$t->get_ok('/account/select_backend?redirect_to=https://example.invalid')->status_is(200)
	->element_exists('a[data-navigation-back][href="/account"]');

# Profile edits must preserve private templates, and public rendering must
# ignore cached HTML even when the data predates this fix.
{
	my $users = $t->app->users;
	my $templates = [{id => 1, name => 'Test train', train => 'RE 6',
		dep_station => 'A', arr_station => 'B'}];
	my $legacy = {
		bio => { markdown => '**Old**', html => '<script>old-profile</script>' },
		metadata => [{ key => 'Link', value => {
			markdown => '[website](https://example.org/)',
			html => '<img src=x onerror=alert(1)>',
		}}],
		journey_templates => $templates,
	};
	$users->update_profile(uid => $uid, profile => $legacy);
	$t->get_ok('/p/someone.json')->status_is(200)
		->json_like('/bio', qr{<strong>Old</strong>})
		->json_like('/metadata/0/value/html', qr{rel="me"})
		->json_hasnt('/journey_templates');
	unlike($t->tx->res->json->{bio}, qr{old-profile}, 'cached bio not used in JSON');
	$t->get_ok('/p/someone')->status_is(200)
		->content_unlike(qr{old-profile|onerror=alert});
	$t->get_ok('/account/profile')->status_is(200);
	my $csrf = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
	$t->get_ok('/account/profile?action=save')->status_is(405);
	$t->post_ok('/account/profile' => form => {action => 'save'})->status_is(400);
	$t->post_ok('/account/profile' => form => {
		action => 'save', csrf_token => $csrf, bio => '**New**',
		key_0 => 'Link', value_0 => '<b>literal</b> [site](https://example.org/)',
	})->status_is(302);
	my $profile = $users->get_profile(uid => $uid);
	is_deeply($profile->{journey_templates}, $templates, 'profile save preserves private templates');
	is($profile->{bio}{markdown}, '**New**', 'bio updated');
	$t->get_ok('/p/someone.json')->status_is(200)
		->json_like('/metadata/0/value/html', qr{&lt;b&gt;literal&lt;/b&gt;})
		->json_hasnt('/journey_templates');
	$t->get_ok('/journey/add')->status_is(200)
		->element_exists('form.tlx-manual-form input[name=csrf_token]')
		->element_exists('.tlx-manual-template[data-id="1"][data-train="RE 6"][aria-pressed=false]')
		->element_exists('button#delete_journey_template[disabled][hidden][formnovalidate]')
		->element_exists('button#manual-template-toggle[aria-expanded=false]')
		->element_exists('select#time_quality.browser-default')
		->element_exists('details.tlx-manual-advanced:not([open])')
		->element_exists('details.tlx-manual-template-save:not([open])')
		->element_exists('script[src$="/js/journey-templates.js"]');
	my $manual_dom = $t->tx->res->dom;
	is($manual_dom->at('form.tlx-manual-form [type=submit]')->attr('value'), 'save',
		'implicit form submission saves the journey, not a template');
	$csrf = $manual_dom->at('input[name=csrf_token]')->attr('value');
	$t->post_ok('/journey/add' => form => {
		action => 'delete_template', csrf_token => $csrf, template_id => 1,
	})->status_is(200);
	$profile = $users->get_profile(uid => $uid);
	is($profile->{bio}{markdown}, '**New**', 'template edit preserves bio');
	is($profile->{metadata}[0]{key}, 'Link', 'template edit preserves metadata');
	is_deeply($profile->{journey_templates}, [], 'template update applied');
	$t->get_ok('/journey/add')->status_is(200)->element_exists_not('#manual-templates');
}

for my $subpage (qw(password mail name)) {
	$t->get_ok("/account/${subpage}")->status_is(200);
	$t->text_like( 'button' => qr{Ändern} );
}

$t->get_ok('/account')->status_is(200)
	->element_exists('a[href="/account/select_backend?redirect_to=/account"]');
$t->get_ok('/account/select_backend?redirect_to=/account')->status_is(200);
$t->text_like( 'a[href="#help"]' => qr{Details} );
$t->text_is('#active-backend-label', 'Aktives Backend');
$t->element_exists('#backend-selection input[name=redirect_to][value="/account"]');

my $backend_token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
my $backend_id = $t->app->pg->db->select('users', ['backend_id'], {id => $uid})->hash->{backend_id};
$t->element_exists('.tlx-backend-active[data-active-backend="' . $backend_id . '"]')
	->element_exists_not('button[name=backend][value="' . $backend_id . '"]');
my @alternative_ids = map { $_->attr('value') }
	$t->tx->res->dom->find('#backend-selection button[name=backend]')->each;
my %alternative_ids = map { $_ => 1 } @alternative_ids;
ok(@alternative_ids, 'alternative backends offered');
is(scalar @alternative_ids, scalar keys %alternative_ids, 'no duplicate backend buttons');
for my $path (qw(/account/privacy /account/insight)) {
	$t->get_ok("$path?action=save")->status_is(405);
	$t->post_ok($path => form => {action => 'save'})->status_is(400);
}
# Disabled by default: neither an old URL nor a forged POST enables a hook.
$t->get_ok('/account')->status_is(200)->element_exists_not('a[href="/account/hooks"]');
$t->get_ok('/account/hooks')->status_is(404);
{
	my $users = $t->app->users;
	$users->set_webhook(uid=>$uid, url=>'https://example.invalid/', token=>'', enabled=>1);
	my $calls = 0;
	{
		no warnings qw(redefine once);
		local *Mojo::UserAgent::new = sub { die 'Disabled webhook must not create an HTTP client' };
		$t->app->run_hook($uid, 'checkin', sub { $calls++ });
	}
	is($calls,1,'disabled webhook still completes callback');
	ok($users->get_webhook(uid=>$uid)->{enabled}, 'stored webhook is preserved');
	$users->set_webhook(uid=>$uid, url=>'', token=>'', enabled=>0);
}

$t->post_ok('/account/hooks' => form => {action=>'save', csrf_token=>$backend_token,
	url=>'https://example.invalid/', enabled=>1})->status_is(404);
{
	local $t->app->config->{disable_webhooks} = 0;
	$t->get_ok('/account/hooks')->status_is(200);
	$t->get_ok('/account/hooks?action=save')->status_is(405);
	$t->post_ok('/account/hooks' => form => {action => 'save'})->status_is(400);
}
$t->post_ok('/account/select_backend' => form => {backend => $backend_id})->status_is(400);
$t->post_ok('/account/select_backend' => form => {
	backend => 'invalid', csrf_token => $backend_token,
})->status_is(400);
$t->post_ok('/account/select_backend' => form => {
	backend => $backend_id, csrf_token => $backend_token, redirect_to => '/account',
})->status_is(302)->header_is(Location => '/account');
if (@alternative_ids) {
	my $alternative_id = $alternative_ids[0];
	$t->get_ok('/account/select_backend?backend=' . $alternative_id)->status_is(200)
		->element_exists('.tlx-backend-active[data-active-backend="' . $backend_id . '"]');
	$backend_token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
	$t->post_ok('/account/select_backend' => form => {
		backend => $alternative_id, csrf_token => $backend_token, redirect_to => '/account',
	})->status_is(302)->header_is(Location => '/account');
	$t->get_ok('/account/select_backend')->status_is(200)
		->element_exists('.tlx-backend-active[data-active-backend="' . $alternative_id . '"]')
		->element_exists_not('button[name=backend][value="' . $alternative_id . '"]')
		->element_exists('button[name=backend][value="' . $backend_id . '"]');
	$backend_token = $t->tx->res->dom->at('input[name=csrf_token]')->attr('value');
	$t->post_ok('/account/select_backend' => form => {
		backend => $backend_id, csrf_token => $backend_token, redirect_to => 'https://example.invalid/',
	})->status_is(302)->header_is(Location => '/');
	$t->get_ok('/account/select_backend')->status_is(200)
		->element_exists('.tlx-backend-active[data-active-backend="' . $backend_id . '"]');
}

# A disabled integration must not query or synchronize even a stored link.
{
	my $db = $t->app->pg->db;
	$db->insert('traewelling', {user_id=>$uid, push_sync=>1, pull_sync=>0,
		token=>'test-only'});
	{
		no warnings qw(redefine once);
		local *Travelynx::Model::Traewelling::get = sub { die 'Disabled integration must not query account status' };
		local *Travelynx::Model::Traewelling::get_pushable_accounts = sub { die 'Disabled integration must not synchronize' };
		local *Travelynx::Model::Traewelling::get_pull_accounts = sub { die 'Disabled integration must not synchronize' };
		$t->get_ok('/account')->status_is(200)->element_exists_not('a[href="/account/traewelling"]');
		for my $path (qw(/account/traewelling /oauth/traewelling)) {
			$t->get_ok($path)->status_is(404);
			$t->post_ok($path => form => {action=>'config', csrf_token=>$backend_token})->status_is(404);
		}
		$t->app->start('traewelling');
		pass('direct synchronization exits without DB or backend access');
	}
	is($db->select('traewelling', ['token'], {user_id=>$uid})->hash->{token},
		'test-only', 'stored link is retained');
	$db->delete('traewelling', {user_id=>$uid});
}

$t->get_ok('/history')->status_is(200)
	->text_is('#history-years-title', 'Jahresübersicht')
	->text_is('#history-export-title', 'Datenexport')
	->element_exists('.tlx-history-dashboard .tlx-history-reconstruction form[action="/history/reconstruct"][method=post] input[name=csrf_token]')
	->element_exists('.tlx-history-dashboard #osm-job-status[data-url][aria-live=polite]')
	->element_exists_not('.tlx-history-dashboard a[href="/journey/add"]')
	->element_exists_not('.tlx-history-tools a[href="/journey/add"]')
	->element_exists_not('.tlx-history-add');
is_deeply([map { $_->attr('href') } $t->tx->res->dom->find('.tlx-history-tools a')->each],
	[qw(/history/map /history/commute /history/sorted /cancelled /fgr /history.json /history.csv)],
	'all history actions remain available in the separate tool cards');
$t->text_like( 'a[href="/history/map"] span' => qr{Fahrten auf der Karte} );
$t->get_ok('/history/day/2018-10-16.gpx')->status_is(404);
# Keep history loaded for the following reconstruction form's CSRF token.
$t->get_ok('/history')->status_is(200);

# Queue lifecycle against the real migrated PostgreSQL schema. A readable
# placeholder graph suffices for the HTTP endpoint; no router runs here.
{
	my ($graph, $path) = tempfile(UNLINK => 1);
	local $ENV{TRAVELYNX_OSM_RAIL_DB} = $path;
	my $jobs = $t->app->osm_jobs;
	is($jobs->latest($uid), undef, 'no previous reconstruction');
	$t->get_ok('/history/reconstruct/status')->status_is(200)
		->header_is('Cache-Control' => 'private, no-store')->json_is('/status', 'none');
	$t->get_ok('/history')->status_is(200);
	my $csrf = $t->tx->res->dom->at('form[action="/history/reconstruct"] input[name=csrf_token]')->attr('value');
	$t->post_ok('/history/reconstruct' => form => {})->status_is(400);
	is($jobs->latest($uid), undef, 'invalid CSRF did not create job');
	$t->post_ok('/history/reconstruct' => form => {csrf_token => $csrf})->status_is(302);
	my $job = $jobs->latest($uid);
	is($job->{status}, 'queued', 'job queued via HTTP');
	$t->get_ok('/history')->status_is(200)->text_like('#osm-started-notice span', qr{Die Routenberechnung wurde gestartet});
	$t->post_ok('/history/reconstruct' => form => {csrf_token => $csrf})->status_is(302);
	is($jobs->latest($uid)->{id}, $job->{id}, 'second request keeps same job');
	is($jobs->latest(-1), undef, 'other user cannot see job');
	is($jobs->claim_next->{id}, $job->{id}, 'claim oldest job');
	is($jobs->latest($uid)->{status}, 'running', 'running state persisted');
	is($jobs->enqueue($uid), undef, 'running job blocks duplicate');
	is($jobs->claim_next, undef, 'no other queued job');
	my $db = $t->app->pg->db;
	$db->query('select pg_advisory_lock(782211)');
	is($jobs->with_worker_lock(sub { die 'unexpected concurrent claim' }), 0, 'another processor cannot claim while locked');
	$jobs->recover_interrupted($db);
	$db->query('select pg_advisory_unlock(782211)');
	is($jobs->latest($uid)->{status}, 'queued', 'interrupted job recovered');
	is($jobs->claim_next->{id}, $job->{id}, 'reclaim interrupted job');
	my $counts = {total => 3, processed => 2, succeeded => 1, skipped => 1, failed => 0};
	$jobs->update_progress($job->{id}, $counts);
	my $running = $jobs->latest($uid);
	is_deeply([@{$running}{qw(total processed succeeded skipped failed)}], [3,2,1,1,0], 'progress persisted');
	$counts->{processed} = 3;
	$counts->{failed} = 1;
	$jobs->complete($job->{id}, $counts);
	is($jobs->latest($uid)->{status}, 'done', 'completion persisted');
	is($jobs->fail($job->{id}, 'late error'), 0, 'late failure cannot replace completed job');
	my $next = $jobs->enqueue($uid);
	ok($next->{id} != $job->{id}, 'new job allowed after completion');
	my $interrupted = eval {
		$jobs->with_worker_lock(sub {
			my ($worker_db) = @_;
			is($jobs->claim_next($worker_db)->{id}, $next->{id}, 'processor claims under lock');
			$jobs->update_progress($next->{id}, $counts, $worker_db);
			die "interrupted\n";
		});
		1;
	};
	ok(!$interrupted, 'interrupted pass reports error');
	$jobs->with_worker_lock(sub {
		my ($worker_db) = @_;
		$jobs->recover_interrupted($worker_db);
		my $recovered = $jobs->latest($uid);
		is($recovered->{status}, 'queued', 'next pass recovers without process restart');
		is_deeply([@{$recovered}{qw(total processed succeeded skipped failed)}],
			[0,0,0,0,0], 'abandoned progress reset');
		is($jobs->claim_next($worker_db)->{id}, $next->{id}, 'reclaim recovered job');
		$jobs->fail($next->{id}, 'test error', $worker_db);
	});
	is($jobs->latest($uid)->{status}, 'failed', 'failure persisted');
	is($jobs->latest($uid)->{message}, 'test error', 'failure message persisted');

	# A very short job may finish before the initial history redirect.
	$t->post_ok('/history/reconstruct' => form => {csrf_token => $csrf})->status_is(302);
	my $fast = $jobs->claim_next;
	ok($fast, 'fast job claimed');
	$jobs->complete($fast->{id}, $counts);
	$t->get_ok('/history')->status_is(200)->element_exists_not('#osm-started-notice')
		->element_exists('#osm-job-status[data-status=done]')
		->text_is('.tlx-osm-heading span', 'Abgeschlossen')
		->element_exists('.tlx-osm-state.is-done .material-icons')
		->element_exists('#osm-job-status progress[max=3][value=3]');
}


for my $format (qw(json csv)) {
	$t->get_ok("/history.$format")->status_is(200)->header_is('Cache-Control' => 'private, no-store');
}

$t->get_ok('/history/map')->status_is(200);
$t->text_like( 'button[type="submit"]' => qr{Anzeigen} );

$t->get_ok('/history/commute')->status_is(200);
$t->text_like( 'button[type="submit"]' => qr{Anzeigen} );

$t->get_ok('/journey/add')->status_is(200);
$t->text_like( 'button[type="submit"][name="action"][value="save"]' => qr{Fahrt hinzufügen} );

# The display routes are GET, but none of their write actions may be.
my $ajax_token = $t->tx->res->dom->at('meta[name=csrf-token]')->attr('content');
for my $action (qw(save save_template delete_template)) {
	$t->get_ok("/journey/add?action=$action")
		->status_is(405)->header_is(Allow => 'POST');
	$t->post_ok('/journey/add' => form => {action => $action})->status_is(400);
	$t->post_ok('/journey/add' => form => {action => $action, csrf_token => 'invalid'})->status_is(400);
}
$t->get_ok('/checkin/add?action=save')->status_is(405);
$t->post_ok('/checkin/add' => form => {action => 'save'})->status_is(400);

# Same session protection for the AJAX browser API, with its normal JSON
# error envelope. Valid tokens proceed to ordinary action validation.
$t->post_ok('/action' => form => {action => 'delete'})->status_is(200)
	->json_is('/success', 0)->json_like('/error', qr{Sicherheitscheck});
for my $encoding (qw(form json)) {
	$t->post_ok('/action' => $encoding => {action => 'test-invalid-action', csrf_token => $ajax_token})
		->status_is(200)->json_is('/error', 'invalid action value');
}

done_testing();
