# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
use Travelynx::Helper::Security qw(random_bytes secure_token session_stamp share_signature token_matches internal_redirect);

is(length random_bytes(16), 16, 'exact random-byte count');
my @tokens = map {secure_token()} 1..16;
ok(!grep(!/\A[0-9a-f]{64}\z/, @tokens), '256-bit token encoding');
my %unique = map {$_=>1} @tokens;
is(keys %unique, 16, 'independently generated tokens');
my $stamp = session_stamp('old hash');
ok(token_matches($stamp, session_stamp('old hash')), 'same credential verifies session');
ok(!token_matches($stamp, session_stamp('new hash')), 'password change revokes session');
ok(!token_matches($stamp, undef), 'legacy session rejected');

my $ride = {id=>42, checkin_ts=>'1234.000000', sched_dep_ts=>'1500.000000',
	dep_eva=>1001, backend_id=>1};
my $archive = share_signature('secret', 1, 'archive', $ride);
my $live = share_signature('secret', 1, 'live', $ride);
ok(token_matches($archive, $archive), 'archive token verifies');
ok(!token_matches($archive, $live), 'live and archive domains separate');
ok(!token_matches($archive, '1001-223-1500'), 'legacy predictable token rejected');
ok(!token_matches($archive, share_signature('secret', 2, 'archive', $ride)), 'token bound to user');
ok(!token_matches($archive, share_signature('secret', 1, 'archive', {%$ride,id=>43})), 'token bound to journey');
ok(!token_matches($archive, share_signature('changed', 1, 'archive', $ride)), 'secret rotation revokes links');
ok(token_matches($live, share_signature('secret', 1, 'live',
	{%$ride,checkin_ts=>1234,sched_dep_ts=>1500,from_eva=>1001})), 'live and archived representations agree');
ok(!token_matches($live, share_signature('secret', 1, 'live', {%$ride,checkin_ts=>1235})), 'token bound to check-in');
ok(!token_matches($live, share_signature('secret', 1, 'live', {%$ride,backend_id=>2})), 'token bound to backend');
is(share_signature('secret', 1, 'live', {id=>42}), undef, 'missing identity refused');

is(internal_redirect('/history/2026?q=RE6'), '/history/2026?q=RE6', 'internal destination retained');
for my $path (undef, '', 'https://other.invalid/', '//other.invalid/', '/\\other.invalid/', '/%2fother.invalid/', '/%5cother.invalid/', "/\t/other.invalid") {
	is(internal_redirect($path), '/', 'external or malformed destination rejected');
}
done_testing;
