#!/usr/bin/env perl

# Copyright (C) 2020 Birte Kristina Friesel <derf@finalrewind.org>
#
# SPDX-License-Identifier: MIT

use Mojo::Base -strict;

# Tests the standard registration -> verification -> successful login flow

use Test::More;
use Test::Mojo;

# Include application
use FindBin;
require "$FindBin::Bin/../index.pl";

my $t = Test::Mojo->new('Travelynx');

$t->ua->on( start => sub { $_[1]->req->headers->accept_language('de-DE') } );

if ( not $t->app->config->{db} ) {
	plan( skip_all => 'No database configured' );
}

$t->app->pg->db->query('drop schema if exists travelynx_test_02 cascade');
$t->app->pg->db->query('create schema travelynx_test_02');
$t->app->pg->db->query('set search_path to travelynx_test_02');
$t->app->pg->on(
	connection => sub {
		my ( $pg, $dbh ) = @_;
		$dbh->do('set search_path to travelynx_test_02');
	}
);

$t->app->config->{mail}->{disabled} = 1;

$ENV{__TRAVELYNX_TEST_MINI_IRIS} = 1;
$t->app->start( 'database', 'migrate' );

if ( $ENV{TRAVELYNX_TEST_DBDB_FIXTURE} ) {
	# Check the actual migration output from the synthetic Docker fixture.
	my $data = $t->app->stations->get_bahn_stationinfo(eva => 8000001);
	is($data && $data->{1}{direction}, 'l', 'synthetic platform directions imported');
	ok($data && $data->{1}{kopfgleis}, 'terminal platform imported');
	is($data && $data->{2}{direction_from}{KD}, 'l', 'direction by origin imported');
}

my $csrf_token
  = $t->ua->get( $t->app->config->{registration}{link} )
  ->res->dom->at('input[name=csrf_token]')->attr('value');

# Successful registration
$t->post_ok(
	$t->app->config->{registration}{link} => form => {
		csrf_token => $csrf_token,
		dt         => 1,
		user       => 'someone',
		email      => 'foo@example.org',
		password   => 'foofoofoo',
		password2  => 'foofoofoo',
	}
);
$t->status_is(200)->content_like(qr{Verifizierungslink});

# Failed registration (CSRF)
$t->post_ok(
	$t->app->config->{registration}{link} => form => {
		csrf_token => $csrf_token,
		user       => 'noone',
		email      => 'foo2@example.org',
		password   => 'foofoofoo',
		password2  => 'foofoofoo',
	}
);
$t->status_is(400)->content_like(qr{CSRF});

# Failed registration (user name not available)
$t->post_ok(
	$t->app->config->{registration}{link} => form => {
		csrf_token => $csrf_token,
		dt         => 1,
		user       => 'someone',
		email      => 'foo@example.org',
		password   => 'foofoofoo',
		password2  => 'foofoofoo',
	}
);
$t->status_is(200)->content_like(qr{Name bereits vergeben});

$csrf_token = $t->ua->get('/login')->res->dom->at('input[name=csrf_token]')
  ->attr('value');

# Failed login (not verified yet)
$t->post_ok(
	'/login' => form => {
		csrf_token => $csrf_token,
		user       => 'someone',
		password   => 'foofoofoo',
	}
);
$t->status_is(400)->content_like(qr{nicht freigeschaltet});

my $res = $t->app->pg->db->select( 'users', ['id'], { name => 'someone' } );
my $uid = $res->hash->{id};
$res = $t->app->pg->db->select( 'pending_registrations', ['token'],
	{ user_id => $uid } );
my $token = $res->hash->{token};

# Successful verification
$t->get_ok("/reg/${uid}/${token}");
$t->status_is(200)->content_like(qr{freigeschaltet});

# Failed login (wrong password)
$t->post_ok(
	'/login' => form => {
		csrf_token => $csrf_token,
		user       => 'someone',
		password   => 'definitely invalid',
	}
);
$t->status_is(400)->content_like(qr{falsches Passwort});

# Successful login
$t->post_ok(
	'/login' => form => {
		csrf_token => $csrf_token,
		user       => 'someone',
		password   => 'foofoofoo',
	}
);
$t->status_is(302)->header_is( location => '/' );

# Request deletion

$csrf_token = $t->ua->get('/account')->res->dom->at('input[name=csrf_token]')
  ->attr('value');

$t->post_ok(
	'/delete' => form => {
		action     => 'delete',
		csrf_token => $csrf_token,
		password   => 'foofoofoo',
	}
);
$t->status_is(302)->header_is( location => '/account' );
$t->get_ok('/account');
$t->status_is(200)->content_like(qr{wird gelöscht});

$t->post_ok(
	'/delete' => form => {
		action     => 'undelete',
		csrf_token => $csrf_token,
	}
);
$t->status_is(302)->header_is( location => '/account' );
$t->get_ok('/account');
$t->status_is(200)->content_unlike(qr{wird gelöscht});

$csrf_token
  = $t->ua->get('/account/password')->res->dom->at('input[name=csrf_token]')
  ->attr('value');

$t->post_ok(
	'/account/password' => form => {
		csrf_token => $csrf_token,
		oldpw      => 'foofoofoo',
		newpw      => 'barbarbar',
		newpw2     => 'barbarbar',
	}
);
$t->status_is(302)->header_is( location => '/account' );

$csrf_token = $t->ua->get('/account')->res->dom->at('input[name=csrf_token]')
  ->attr('value');
$t->post_ok(
	'/logout' => form => {
		csrf_token => $csrf_token,
	}
);
$t->status_is(302)->header_is( location => '/login' );

$csrf_token = $t->ua->get('/login')->res->dom->at('input[name=csrf_token]')
  ->attr('value');
$t->post_ok(
	'/login' => form => {
		csrf_token => $csrf_token,
		user       => 'someone',
		password   => 'barbarbar',
	}
);
$t->status_is(302)->header_is( location => '/' );

$csrf_token = $t->ua->get('/account')->res->dom->at('input[name=csrf_token]')
  ->attr('value');
$t->post_ok(
	'/logout' => form => {
		csrf_token => $csrf_token,
	}
);
$t->status_is(302)->header_is( location => '/login' );

$csrf_token = $t->ua->get('/recover')->res->dom->at('input[name=csrf_token]')
  ->attr('value');
$t->post_ok(
	'/recover' => form => {
		csrf_token => $csrf_token,
		action     => 'initiate',
		user       => 'someone',
		email      => 'foo@example.org',
	}
);
$t->status_is(200)->text_is('.card-title', 'Passwort wird zurückgesetzt');

$res = $t->app->pg->db->select( 'pending_passwords', ['token'],
	{ user_id => $uid } );
$token = $res->hash->{token};

$t->get_ok("/recover/${uid}/${token}")
  ->status_is(200)
  ->content_like(qr{Neues Passwort eintragen})
  ->element_exists('form.tlx-auth-card input[name=id][type=hidden]')
  ->element_exists('form.tlx-auth-card input[name=token][type=hidden]')
  ->element_exists('form.tlx-auth-card input[name=newpw][autocomplete=new-password]')
  ->element_exists('form.tlx-auth-card input[name=newpw2][autocomplete=new-password]')
  ->element_exists('[data-navigation-back][href="/login"]');

$t->post_ok(
	'/recover' => form => {
		csrf_token => $csrf_token,
		action     => 'set_password',
		id         => $uid,
		token      => $token,
		newpw      => 'foofoofoo2',
		newpw2     => 'foofoofoo2',
	}
);
$t->status_is(302)->header_is( location => '/account' );

# The reset token was consumed atomically with the password update.
ok(!$t->app->users->verify_password_token(uid=>$uid, token=>$token), 'reset token is single-use');
ok(!$t->app->users->set_password(uid=>$uid,password=>'not-used',reset_token=>$token),
	'consumed token cannot replace the password');

# Run the actual maintenance command in this dedicated test schema.
{
	my $db = $t->app->pg->db;
	# One long-inactive verified user with an old notice, another without,
	# one explicit deletion request, and one unverified registration.
	$db->query(q{
		update users set last_seen = now() - interval '3 years',
			deletion_notified = now() - interval '2 years' where id = ?
	}, $uid);
	my $inactive = $db->query(q{
		insert into users (name, status, public_level, email, registered_at, last_seen)
		values ('inactive', 1, 10, 'inactive@example.org',
			now() - interval '3 years', now() - interval '3 years') returning id
	})->hash->{id};
	my $delete = $db->query(q{
		insert into users (name, status, public_level, email, registered_at, last_seen, deletion_requested)
		values ('delete-me', 1, 10, 'delete@example.org', now(),
			now(), now() - interval '4 days') returning id
	})->hash->{id};
	my $pending = $db->query(q{
		insert into users (name, status, public_level, email, registered_at, last_seen)
		values ('pending', 0, 10, 'pending@example.org',
			now() - interval '3 days', now() - interval '3 days') returning id
	})->hash->{id};
	$db->insert('pending_registrations', {user_id => $pending, token => 'pending'});
	$db->query(q{insert into pending_passwords (user_id, token, requested_at)
		values (?, 'expired', now() - interval '3 days')}, $uid);
	$db->query(q{insert into pending_mails (user_id, email, token, requested_at)
		values (?, 'expired@example.org', 'expired', now() - interval '3 days')}, $uid);
	$t->app->start('maintenance');
	ok($db->select('users', ['id'], {id => $uid})->hash,
		'verified account survives even with an expired inactivity notice');
	my $retained = $db->select('users', ['id', 'deletion_notified'], {id => $inactive})->hash;
	ok($retained, 'inactive account without notice survives');
	is($retained->{deletion_notified}, undef, 'no inactivity notification scheduled');
	ok(!$db->select('users', ['id'], {id => $delete})->hash, 'explicit deletion completed');
	ok(!$db->select('users', ['id'], {id => $pending})->hash, 'old unverified account pruned');
	ok(!$db->select('pending_registrations', ['user_id'], {user_id => $pending})->hash,
		'expired registration token removed');
	ok(!$db->select('pending_passwords', ['user_id'], {user_id => $uid})->hash,
		'expired password request removed');
	ok(!$db->select('pending_mails', ['user_id'], {user_id => $uid})->hash,
		'expired mail change removed');
}

$t->app->pg->db->query('drop schema travelynx_test_02 cascade');
done_testing();
