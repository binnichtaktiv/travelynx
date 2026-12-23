#!/usr/bin/env perl

# Copyright (C) 2020 Birte Kristina Friesel <derf@finalrewind.org>
#
# SPDX-License-Identifier: MIT

use Mojo::Base -strict;

use Test::More;
use Test::Mojo;
use File::Temp qw(tempdir);

# Include application
use FindBin;
require "$FindBin::Bin/../index.pl";

my $t = Test::Mojo->new('Travelynx');

my $reg_link = $t->app->config->{registration}{link};

$t->ua->on( start => sub { $_[1]->req->headers->accept_language('de-DE') } );

$t->get_ok('/')->status_is(200);
$t->text_like( '.tlx-public-actions a[href="' . $reg_link . '"]' => qr{Registrieren} );
$t->text_like( '.tlx-public-actions a[href="/login"]'            => qr{Anmelden} );
$t->element_exists('.tlx-public-hero h1');
is($t->tx->res->dom->find('.tlx-public-feature')->size, 4, 'four feature cards');
$t->element_exists_not('[data-navigation-back]');

my $theme = $t->tx->res->dom->at('link#theme')->attr('href');
like($theme, qr{^/static/_assets/[a-f0-9]{20}/css/(?:light|dark)\.min\.css$},
	'layout uses content-addressed theme URL');
my ($hash) = $theme =~ m{/static/_assets/([a-f0-9]{20})/};
$t->get_ok($theme)->status_is(200);
$t->get_ok("/static/_assets/$hash/manifest.json")->status_is(200)->json_is('/start_url', '/');
$t->get_ok("/static/_assets/$hash/fonts/MaterialIcons-Regular.woff2")->status_is(200);
$t->get_ok("/service-worker.js?v=$hash")->status_is(200);

$t->get_ok('/about')->status_is(200);
$t->get_ok('/api')->status_is(200);
$t->get_ok('/changelog')->status_is(200);
$t->get_ok('/legend')->status_is(200);
$t->get_ok('/offline.html')->status_is(200);

# Missing optional pages should be ordinary 404 responses, not server errors.
if ( !$t->app->legal_page_available('imprint') ) {
	$t->get_ok('/impressum')->status_is(404);
	$t->get_ok('/login')->status_is(200)->element_exists_not('a[href="/impressum"]');
}
if ( !$t->app->legal_page_available('terms-of-service') ) {
	$t->get_ok('/tos')->status_is(404);
	$t->get_ok('/login')->status_is(200)->element_exists_not('a[href="/tos"]');
}

$t->get_ok('/login')->status_is(200);
$t->element_exists('form.tlx-auth-card input[name="csrf_token"]');
$t->element_exists('form.tlx-auth-card input[name=user][autocomplete=username]');
$t->element_exists('form.tlx-auth-card input[name=password][autocomplete=current-password]');
$t->element_exists('form.tlx-auth-card a[href="/recover"]');
$t->element_exists('.tlx-auth-switch a[href="' . $reg_link . '"]');
$t->element_exists('[data-navigation-back][href="/"]');
$t->text_like('form.tlx-auth-card button[type=submit]' => qr{Anmelden});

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
$t->text_like('form.tlx-auth-card button[type=submit]' => qr{Registrieren});

# Protected sites should redirect to login form

for my $protected (qw(/account /account/password /history /s/EE)) {
	$t->get_ok($protected)->text_like( 'button' => qr{Anmelden} );
}

# Otherwise, we expect a 404
$t->get_ok('/definitelydoesnotexist')->status_is(404);

# Exercise actual rendering from an instance's optional template directory.
my $local = tempdir(CLEANUP => 1);
for my $name (qw(imprint terms-of-service)) {
	open my $fh, '>', "$local/$name.html.ep" or die $!;
	print {$fh} "Local template fixture: $name";
	close $fh or die $!;
}
unshift @{ $t->app->renderer->paths }, $local;
$t->get_ok('/impressum')->status_is(200)->content_like(qr{Local template fixture: imprint});
$t->get_ok('/tos')->status_is(200)->content_like(qr{Local template fixture: terms-of-service});
$t->get_ok('/about')->status_is(200)->content_like(qr{Local template fixture: imprint});
$t->get_ok('/login')->status_is(200)->element_exists('a[href="/tos"]');
$t->get_ok($reg_link)->status_is(200)
  ->element_exists('form.tlx-auth-card a[href="/tos"]')
  ->element_exists('.tlx-auth-legal a[href="/impressum"]');

# Rendering a disabled-registration state must not generate a registration link.
{
	local $t->app->config->{registration}{disabled} = 1;
	$t->get_ok('/')->status_is(200)
	  ->element_exists('.tlx-public-actions a[href="/login"]')
	  ->element_exists_not('.tlx-public-actions a[href="' . $reg_link . '"]');
	$t->get_ok('/login')->status_is(200)
	  ->element_exists_not('.tlx-auth-switch a[href="' . $reg_link . '"]');
}


done_testing();
