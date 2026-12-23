#!/usr/bin/env perl

# Copyright (C) 2020 Birte Kristina Friesel <derf@finalrewind.org>
#
# SPDX-License-Identifier: MIT

use Mojo::Base -strict;

use Test::More;
use Test::Mojo;

# Include application
use FindBin;
require "$FindBin::Bin/../index.pl";

my $t = Test::Mojo->new('Travelynx');

my $reg_link = $t->app->config->{registration}{link};

$t->ua->on( start => sub { $_[1]->req->headers->accept_language('en-US') } );

$t->get_ok('/')->status_is(200)->element_exists('html[lang="en-US"]');
$t->text_like( '.tlx-public-actions a[href="' . $reg_link . '"]' => qr{Register} );
$t->text_like( '.tlx-public-actions a[href="/login"]'            => qr{Login} );
$t->element_exists('.tlx-public-hero h1');
is($t->tx->res->dom->find('.tlx-public-feature')->size, 4, 'four feature cards');
$t->element_exists_not('[data-navigation-back]');

$t->get_ok('/about')->status_is(200);
$t->get_ok('/api')->status_is(200);
$t->get_ok('/changelog')->status_is(200);
$t->get_ok('/legend')->status_is(200)->content_like(qr{Departures and route})->content_unlike(qr{Abfahrtstafel});
$t->get_ok('/offline.html')->status_is(200);

$t->get_ok('/login')->status_is(200);
$t->element_exists('form.tlx-auth-card input[name="csrf_token"]');
$t->element_exists('form.tlx-auth-card input[name=user][autocomplete=username]');
$t->element_exists('form.tlx-auth-card input[name=password][autocomplete=current-password]');
$t->element_exists('form.tlx-auth-card a[href="/recover"]');
$t->element_exists('.tlx-auth-switch a[href="' . $reg_link . '"]');
$t->element_exists('[data-navigation-back][href="/"]');
$t->text_like('form.tlx-auth-card button[type=submit]' => qr{Login});

$t->get_ok('/recover')->status_is(200)
  ->element_exists('form.tlx-auth-card input[name=csrf_token]')
  ->element_exists('form.tlx-auth-card input[name=email][type=email]')
  ->element_exists('[data-navigation-back][href="/login"]');

$t->get_ok($reg_link)->status_is(200)
  ->element_exists('form.tlx-auth-card input[name=csrf_token]')
  ->element_exists('form.tlx-auth-card input[name=dt]')
  ->element_exists('form.tlx-auth-card input[name=password][autocomplete=new-password]')
  ->element_exists('form.tlx-auth-card input[name=password2][autocomplete=new-password]')
  ->element_exists('.tlx-auth-switch a[href="/login"]')
  ->element_exists('[data-navigation-back][href="/login"]');
if ($t->app->legal_page_available('imprint')) {
	$t->element_exists('.tlx-auth-legal a[href="/impressum"]');
} else {
	$t->element_exists_not('a[href="/impressum"]');
}
if ($t->app->legal_page_available('terms-of-service')) {
	$t->element_exists('form.tlx-auth-card a[href="/tos"]');
} else {
	$t->element_exists_not('a[href="/tos"]');
}
$t->text_like('form.tlx-auth-card button[type=submit]' => qr{Register});

# Protected sites should redirect to login form

for my $protected (qw(/account /account/password /history /s/EE)) {
	$t->get_ok($protected)->text_like( 'button' => qr{Login} );
}

# Otherwise, we expect a 404
$t->get_ok('/definitelydoesnotexist')->status_is(404);

done_testing();
