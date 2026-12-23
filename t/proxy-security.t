# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
BEGIN {
	plan skip_all => 'Mojolicious unavailable' unless eval {require Test::Mojo; 1};
}
use Mojo::URL;
use Travelynx;
use Travelynx::Controller::Account;

my $app = Travelynx->new;
$app->routes->get('/__test-mail-origin')->to(cb => sub {
	my ($c) = @_;
	my $url = Travelynx::Controller::Account::_mail_url($c, 'recover');
	return $c->render(text => defined $url ? "$url" : 'refused');
});
my $t = Test::Mojo->new($app);

$t->get_ok('/login')->status_is(200)
  ->header_is('Cache-Control', 'private, no-store')
  ->header_is('X-Content-Type-Options', 'nosniff')
  ->header_is('X-Frame-Options', 'SAMEORIGIN')
  ->header_is('Referrer-Policy', 'strict-origin');
my ($session) = grep { $_->name eq $app->sessions->cookie_name } @{$t->tx->res->cookies};
ok($session && $session->httponly, 'session cookie has HttpOnly');
is($session ? lc($session->samesite // '') : '', 'lax', 'session has SameSite Lax');

# A fresh anonymous client with secure cookies enabled can still receive a
# Secure cookie through an HTTP upstream; the browser sees HTTPS at the edge.
$app->sessions->secure(1);
my $secure = Test::Mojo->new($app);
$secure->get_ok('/login')->status_is(200);
my ($secure_session) = grep { $_->name eq $app->sessions->cookie_name } @{$secure->tx->res->cookies};
ok($secure_session && $secure_session->secure, 'Secure flag present on proxied session');
ok($secure_session && !length($secure_session->domain // ''), 'session cookie is host-only');

$t->get_ok('/offline.html')->status_is(200);
unlike($t->tx->res->headers->cache_control // '', qr/no-store/, 'offline page policy unchanged');
$t->get_ok('/account/export')->status_is(401)->header_is('Cache-Control', 'private, no-store');

# Use a synthetic request, never real mail or credentials. URL origin must
# not depend on Host / X-Forwarded-Host from the client.
{
	local $app->config->{base_url} = Mojo::URL->new('https://trusted.example');
	$t->get_ok('/__test-mail-origin' => {Host => 'attacker.invalid', 'X-Forwarded-Host' => 'attacker.invalid'})
	  ->status_is(200)->content_is('https://trusted.example/recover');
}
{
	local $app->config->{base_url};
	$app->mode('production');
	$t->get_ok('/__test-mail-origin')->status_is(200)->content_is('refused');
	$app->config->{base_url} = Mojo::URL->new('http://trusted.example');
	$t->get_ok('/__test-mail-origin')->status_is(200)->content_is('refused');
}
done_testing;
