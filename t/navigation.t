#!/usr/bin/env perl
# SPDX-License-Identifier: MIT
use strict;
use warnings;
use Test::More;
use Travelynx::Helper::Navigation qw(back_target journey_add_source);

sub target { return back_target(shift, authenticated => 1, @_); }
is(target('/'), undef, 'home has no parent');
is(target('/account'), '/', 'account returns to home');
for my $subpage (qw(name mail password language privacy social profile hooks insight traewelling)) {
	is(target("/account/$subpage"), '/account', "$subpage returns to account");
}
is(target('/account/social/followers'), '/account/social', 'social list has a parent');
is(target('/account/select_backend', redirect_to => '/account'), '/account', 'backend settings from account');
is(target('/account/select_backend', redirect_to => '/'), '/', 'backend settings from status');
is(target('/account/select_backend', redirect_to => '/s/Essen%20Hbf?hafas=DB'), '/s/Essen%20Hbf?hafas=DB', 'backend settings from station');
is(target('/account/select_backend'), '/account', 'directly opened backend settings');
for my $unsafe ('https://example.invalid', '//example.invalid', '/%2fexample.invalid', '/recover/1/token', '/account/download-export') {
	is(target('/account/select_backend', redirect_to => $unsafe), '/account', 'unsafe backend return context rejected');
}
is(target('/history/2026'), '/history', 'year returns to history');
is(target('/history/2026/12'), '/history/2026', 'month returns to year');
is(target('/history/2026/review'), '/history/2026', 'review returns to year');
is(target('/history/day/2026-12-01.gpx'), '/history/2026', 'GPX confirmation returns to year');
for my $path (qw(/history/map /history/commute /history/sorted /cancelled /fgr /journey/42)) {
	is(target($path), '/history', "$path returns to history");
}
is(target('/journey/42/route-correction'), '/journey/42', 'route correction returns to journey');
is(target('/journey/add'), '/', 'standalone entry returns to status');
for my $source (qw(connect_from repeat_from)) {
	is(target('/journey/add', $source => 42), '/journey/42', "$source returns to source journey");
	is(target('/account/select_backend', redirect_to => "/journey/add?$source=42"),
		"/journey/add?$source=42", "$source survives backend selection");
	is(back_target('/journey/add', $source => 42), '/', "$source requires authentication");
	for my $invalid ('', 0, '042', -1, '1.2', '2147483648', '999999999999', '//example.invalid', '42?token=secret') {
		is(target('/journey/add', $source => $invalid), '/', "$source rejects invalid source ID");
	}
}
is_deeply([journey_add_source(42, 43)], [connect_from => 42], 'connection has precedence');
is_deeply([journey_add_source(undef, 43)], [repeat_from => 43], 'repetition is preserved');
is_deeply([journey_add_source('invalid', '2147483648')], [], 'no invalid context is propagated');
is(target('/journey/add', connect_from => 42, repeat_from => 43), '/journey/42', 'return target uses canonical source');
is(target('/journey/edit', id => 42), '/journey/42', 'POST edit returns to journey');
is(target('/journey/visibility', id => 42), '/journey/42', 'archived visibility returns to journey');
is(target('/journey/visibility'), '/', 'live visibility returns to status');
is(target('/journey/edit', id => '//example.invalid'), '/', 'invalid journey ID is not a return URL');
is(target('/p/example/j/42'), '/p/example', 'public journey returns to profile');
is(target('/status/example/42'), '/status/example', 'public historical status returns to current status');
is(target('/recover/42/secret'), '/login', 'password reset does not return to credential URL');
is(target('/register'), '/login', 'registration returns to sign in');
is(target('/custom-register', registration_path => '/custom-register'), '/login', 'custom registration path');
is(back_target('/account/insight'), '/', 'unauthenticated private page cannot loop to account');
is(back_target('/history/2026/12'), '/', 'unauthenticated private history cannot loop');
is(target('/unknown'), '/', 'unrecognized page has a safe fallback');
done_testing;
