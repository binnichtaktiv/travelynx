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
$t->text_like( 'a[href="' . $reg_link . '"]' => qr{Registrieren} );
$t->text_like( 'a[href="/login"]'            => qr{Anmelden} );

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
$t->element_exists('input[name="csrf_token"]');
$t->text_like( 'button' => qr{Anmelden} );

$t->get_ok('/recover')->status_is(200);

$t->get_ok($reg_link)->status_is(200);
$t->element_exists('input[name="csrf_token"]');
$t->element_exists('a[href="/impressum"]');
$t->text_like( 'button' => qr{Registrieren} );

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

done_testing();
