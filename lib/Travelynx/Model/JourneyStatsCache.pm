package Travelynx::Model::JourneyStatsCache;

# Copyright (C) 2020-2023 Birte Kristina Friesel
#
# SPDX-License-Identifier: AGPL-3.0-or-later

use strict;
use warnings;
use 5.020;
use utf8;

use JSON;

sub new {
	my ( $class, %opt ) = @_;

	return bless( \%opt, $class );
}

# The cache schema stays the same; old calculation results are replaced on
# demand. Use a separate advisory-lock namespace from the OSM worker.
use constant STATS_VERSION => 3;

sub lock_user {
	my ($self, $db, $uid) = @_;
	$db->query('select pg_advisory_xact_lock(782212, ?::integer)', $uid);
}

sub add {
	my ($self, %opt) = @_;
	my $db = $opt{db} // $self->{pg}->db;
	$db->query(q{
		insert into journey_stats (user_id, year, month, data) values (?, ?, ?, ?::jsonb)
		on conflict (user_id, year, month) do update set data = excluded.data
	}, @opt{qw(uid year month)}, JSON->new->encode({
		%{$opt{stats}}, _stats_version => STATS_VERSION,
	}));
}

sub get {
	my ( $self, %opt ) = @_;

	my $db = $opt{db} // $self->{pg}->db;

	my $stats = $db->select(
		'journey_stats',
		['data'],
		{
			user_id => $opt{uid},
			year    => $opt{year},
			month   => $opt{month}
		}
	)->expand->hash;

	my $data = $stats && $stats->{data};
	return undef unless $data && ($data->{_stats_version} // 0) == STATS_VERSION;
	delete $data->{_stats_version};
	return $data;
}

# Statistics are partitioned by real_departure, which must be provided
# when calling this function e.g. after journey deletion or editing.
# If a journey's real_departure has been edited, this function must be
# called twice: once with the old and once with the new value.
sub invalidate {
	my ( $self, %opt ) = @_;

	my $ts  = $opt{ts};
	my $db  = $opt{db} // $self->{pg}->db;
	my $uid = $opt{uid};

	# Serialize invalidation with cache recomputation. A reader must not
	# reinsert pre-edit results after a concurrent correction commits.
	my $tx = $db->begin if $db->dbh->{AutoCommit};
	$self->lock_user($db, $uid);
	$db->query(q{
		delete from journey_stats
		where user_id = ? and ((year = ? and month in (0, ?)) or (year = 0 and month = 0))
	}, $uid, $ts->year, $ts->month);
	$tx->commit if $tx;
}

1;
