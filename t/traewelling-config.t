# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
use Travelynx::Helper::TraewellingConfig qw(traewelling_enabled);

my $oauth = { id => 123, secret => 'test-only' };
ok(!traewelling_enabled({}), 'disabled by default');
ok(!traewelling_enabled({traewelling => {oauth => $oauth}}),
	'previously configured OAuth alone does not opt in');
ok(!traewelling_enabled({disable_traewelling => 1, traewelling => {oauth => $oauth}}),
	'explicit disable wins over valid OAuth');
ok(!traewelling_enabled({disable_traewelling => 0}), 'opt-in without configuration is disabled');
ok(!traewelling_enabled({disable_traewelling => 0, traewelling => {oauth => {}}}),
	'empty OAuth is disabled');
ok(!traewelling_enabled({disable_traewelling => 0, traewelling => {oauth => {id => 123}}}),
	'missing secret is disabled');
ok(!traewelling_enabled({disable_traewelling => 0, traewelling => {oauth => {secret => 'test-only'}}}),
	'missing ID is disabled');
ok(!traewelling_enabled({disable_traewelling => 0, traewelling => {oauth => {id => 123, secret => ''}}}),
	'empty secret is disabled');
ok(!traewelling_enabled({disable_traewelling => 0, traewelling => {oauth => 1}}),
	'invalid OAuth configuration is disabled');
ok(traewelling_enabled({disable_traewelling => 0, traewelling => {oauth => $oauth}}),
	'explicit opt-in with both credentials enables synchronization');
my $config = {disable_traewelling => 0};
traewelling_enabled($config);
is_deeply($config, {disable_traewelling => 0}, 'configuration is not mutated');
done_testing;
