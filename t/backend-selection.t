# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use Travelynx::Helper::BackendSelection qw(backend_selection);

my @backends = (
	{id => 0, name => 'IRIS', type => 'IRIS-TTS', recommended => 1},
	{id => 1, name => 'bahn.de', type => 'DBRIS', recommended => 1},
	{id => 2, name => 'Regional A', type => 'EFA', association => 1},
	{id => 3, name => 'Regional B', type => 'HAFAS', association => 1},
	{id => 4, name => 'Regional C', type => 'EFA', association => 1},
	{id => 5, name => 'Experimental', type => 'MOTIS', experimental => 1},
	{id => 6, name => 'Removed'},
	{id => 7, name => 'Other', type => 'HAFAS'},
	{id => 8, name => 'Legacy', type => 'HAFAS', legacy => 1},
);
my $view = backend_selection(
	backends => \@backends, active_id => 0,
	frequent => [0, 1, 2, 5, 6, 8, 999],
	suggested => [1, 2, 3, 5, 6],
);
is($view->{active}{id}, 0, 'IRIS ID zero recognized as active');
is_deeply([map {$_->{id}} @{$view->{groups}}],
	[qw(recommended frequent suggested association other experimental)],
	'groups follow the user-facing order');
my %groups = map { $_->{id} => [map {$_->{id}} @{$_->{backends}}] } @{$view->{groups}};
is_deeply($groups{recommended}, [1], 'recommended option appears once despite other flags');
is_deeply($groups{frequent}, [2], 'personalized frequent options exclude recommended and active');
is_deeply($groups{suggested}, [3], 'suggestion excludes duplicates and unavailable service');
is_deeply($groups{association}, [4], 'remaining regional alternatives retained');
is_deeply($groups{other}, [7], 'unclassified available services remain selectable');
is_deeply($groups{experimental}, [5,8], 'experimental and legacy services stay in their own group');
my @ids = map {@$_} values %groups;
my %ids = map {$_ => 1} @ids;
is(scalar @ids, scalar keys %ids, 'each alternative appears exactly once');
ok(!$ids{0} && !$ids{6}, 'active and unavailable services have no switch button');

$view = backend_selection(backends => \@backends, active_id => 6);
is($view->{active}{name}, 'Removed', 'stored unavailable backend remains identifiable');
ok(!$view->{active}{type}, 'unavailable active backend can be flagged by template');
$view = backend_selection(backends => \@backends, active_id => 999);
is($view->{active}, undef, 'missing active backend handled without selecting a substitute');
$view = backend_selection(backends => [$backends[0]], active_id => 0);
is_deeply($view->{groups}, [], 'no empty groups if only current backend exists');
done_testing;
