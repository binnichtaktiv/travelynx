#!/usr/bin/env perl
# SPDX-License-Identifier: MIT
use strict;
use warnings;
use Test::More;
use lib 'lib';

BEGIN {
	for my $dependency (qw(Crypt::Eksblowfish::Bcrypt DateTime JSON)) {
		my $path = $dependency =~ s{::}{/}gr;
		plan skip_all => "Missing $dependency" unless eval { require "$path.pm"; 1 };
	}
}
use Travelynx::Model::Users;

{
	package Local::ExportDB;
	sub new {
		bless {
			calls => [],
			rows => {
				users => [
					{id => 1, name => 'first', password => 'hash1'},
					{id => 2, name => 'second', password => 'hash2'},
				],
				in_transit_str => [
					{user_id => 2, train_type => 'ICE'},
				],
				journeys_str => [
					{user_id => 1, journey_id => 11},
					{user_id => 2, journey_id => 22, route => [['A'], ['B']],
						polyline => [[8,52,1],[9,53,2]],
						polyline_source => 'osm', polyline_source_metadata => {router_version => 7},
						polyline_origin_eva => 1, polyline_destination_eva => 2},
				],
			},
		}, $_[0];
	}
	sub select {
		my ($self, $table, $columns, $where) = @_;
		push @{$self->{calls}}, [$table, $columns, $where];
		my @rows = grep {
			my $row = $_;
			!grep { $row->{$_} ne $where->{$_} } keys %$where;
		} @{$self->{rows}{$table}};
		return bless [map { +{%$_} } @rows], 'Local::ExportResult';
	}

	sub query {
		my ($self, $sql, $uid) = @_;
		Test::More::like($sql, qr/join journeys j on j.id = v.journey_id and j.user_id = v.user_id/,
			'provenance joins the same owned journey');
		Test::More::like($sql, qr/where v.user_id = \?/, 'owned export SQL bound to user');
		Test::More::like($sql, qr/p.source_metadata as polyline_source_metadata/, 'exports source metadata');
		push @{$self->{calls}}, ['journeys_with_provenance', $uid];
		return bless [map {+{%$_}} grep {$_->{user_id} == $uid} @{$self->{rows}{journeys_str}}],
			'Local::ExportResult';
	}

	package Local::ExportResult;
	sub expand { $_[0] }
	sub hash { $_[0][0] }
	sub hashes { $_[0] }
	sub each { @{$_[0]} }
}

my $db = Local::ExportDB->new;
my $users = Travelynx::Model::Users->new;

is(scalar $users->get_export_data(db => $db), undef, 'missing user is rejected');
is_deeply($db->{calls}, [], 'no query without a user');
is(scalar $users->get_export_data(uid => 999, db => $db), undef, 'unknown user is rejected');
is_deeply($db->{calls}, [['users', '*', {id => 999}]], 'no journeys queried for unknown user');

$db->{calls} = [];
my $data = $users->get_export_data(uid => 2, db => $db);
is_deeply($data, {
	account => {id => 2, name => 'second'},
	in_transit => [{user_id => 2, train_type => 'ICE'}],
	journeys => [{user_id => 2, journey_id => 22, route => [['A'], ['B']],
		polyline => [[8,52,1],[9,53,2]], polyline_source => 'osm',
		polyline_source_metadata => {router_version => 7},
		polyline_origin_eva => 1, polyline_destination_eva => 2}],
}, 'only selected user and their data, without password hash');
is_deeply($db->{calls}, [
	['users', '*', {id => 2}],
	['in_transit_str', '*', {user_id => 2}],
	['journeys_with_provenance', 2],
], 'every query is restricted to the requested user');
is($db->{rows}{users}[1]{password}, 'hash2', 'stored password remains untouched');
$data = $users->get_export_data(uid => 1, db => $db);
is_deeply($data->{in_transit}, [], 'empty current journey collection');
is_deeply($data->{journeys}, [{user_id => 1, journey_id => 11}], 'first user has only own journeys');
ok(!exists $data->{account}{password}, 'first password also excluded');
done_testing;
