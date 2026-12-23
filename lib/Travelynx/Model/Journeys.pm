package Travelynx::Model::Journeys;

# Copyright (C) 2020-2023 Birte Kristina Friesel
#
# SPDX-License-Identifier: AGPL-3.0-or-later

use strict;
use warnings;
use 5.020;
use utf8;

use DateTime;
use DateTime::Format::Strptime;
use GIS::Distance;
use JSON;
use Travelynx::Helper::JourneyDetails qw(journey_duration journey_timing);
use Travelynx::Helper::JourneyEdit qw(route_indexes reconcile_route manual_time_edit shift_route_times);
use Travelynx::Helper::JourneyStats qw(summarize_journeys);
use Travelynx::Helper::HistoryView qw(rank_history);
use Travelynx::Helper::TrainLabel qw(train_label);
use Travelynx::Helper::MapGeometry qw(ride_polyline_indices);
use Travelynx::Helper::OSMRoute qw(route_signature ridden_coordinates);

my %visibility_itoa = (
	100 => 'public',
	80  => 'travelynx',
	60  => 'followers',
	30  => 'unlisted',
	10  => 'private',
);

my %visibility_atoi = (
	public    => 100,
	travelynx => 80,
	followers => 60,
	unlisted  => 30,
	private   => 10,
);

my @month_name
  = (
	qw(Januar Februar März April Mai Juni Juli August September Oktober November Dezember)
  );

sub epoch_to_dt {
	my ($epoch) = @_;

	# Bugs (and user errors) may lead to undefined timestamps. Set them to
	# 1970-01-01 to avoid crashing and show obviously wrong data instead.
	$epoch //= 0;

	return DateTime->from_epoch(
		epoch     => $epoch,
		time_zone => 'Europe/Berlin',
		locale    => 'de-DE',
	);
}

sub new {
	my ( $class, %opt ) = @_;

	return bless( \%opt, $class );
}

sub stats_cache {
	my ($self) = @_;
	return $self->{stats_cache};
}

# Returns (journey id, error)
# Must be called during a transaction.
# Must perform a rollback on error.
sub add {
	my ( $self, %opt ) = @_;

	my $db          = $opt{db};
	my $uid         = $opt{uid};
	my $now         = DateTime->now( time_zone => 'Europe/Berlin' );
	my $dep_station = $self->{stations}
	  ->search( $opt{dep_station}, backend_id => $opt{backend_id}, db => $db );
	my $arr_station = $self->{stations}
	  ->search( $opt{arr_station}, backend_id => $opt{backend_id}, db => $db );

	if ( not $dep_station ) {
		return ( undef, 'Unbekannter Startbahnhof' );
	}
	if ( not $arr_station ) {
		return ( undef, 'Unbekannter Zielbahnhof' );
	}

	my $daily_journey_count = $db->select(
		'journeys_str',
		'count(*) as count',
		{
			user_id     => $uid,
			real_dep_ts => {
				-between => [
					$opt{rt_departure}->clone->subtract( days => 1 )->epoch,
					$opt{rt_departure}->epoch
				],
			},
		}
	)->hash->{count};

	if ( $daily_journey_count >= 100 ) {
		return ( undef,
"In den 24 Stunden vor der angegebenen Abfahrtszeit wurden ${daily_journey_count} weitere Fahrten angetreten. Das kann nicht stimmen."
		);
	}

	my @route;

	if ( $opt{route} ) {
		my $parser = DateTime::Format::Strptime->new(
			pattern   => '%d.%m.%Y %H:%M',
			locale    => 'de_DE',
			time_zone => 'Europe/Berlin'
		);
		my @unknown_stations;
		my $prev_epoch = 0;

		for my $station ( @{ $opt{route} } ) {
			my $ts;
			my %station_data;
			if ( $station
				=~ m{ ^ (?<stop> [^@]+? ) \s* [@] \s* (?<timestamp> .+ ) $ }x )
			{
				$station = $+{stop};
				$ts      = $parser->parse_datetime( $+{timestamp} );
				if (!$ts && !$opt{lax}) {
					return (undef, "Ungültiger Zeitstempel am Halt $station");
				}
				if ($ts) {
					my $epoch = $ts->epoch;
					if ( $epoch < $prev_epoch ) {
						return ( undef,
'Zeitstempel der Unterwegshalte müssen monoton steigend sein (keine Zeitreisen und keine Portale)'
						);
					}
					$station_data{sched_arr} = $epoch;
					$station_data{sched_dep} = $epoch;
					$prev_epoch              = $epoch;
				}
			}
			my $station_info = $self->{stations}
			  ->search( $station, backend_id => $opt{backend_id}, db => $db );
			if ($station_info) {
				$station_data{lat} = $station_info->{lat};
				$station_data{lon} = $station_info->{lon};
				push(
					@route,
					[
						$station_info->{name}, $station_info->{eva},
						\%station_data,
					]
				);
			}
			else {
				push( @route,            [ $station, undef, {} ] );
				push( @unknown_stations, $station );
			}
		}

		if ( not $opt{lax} ) {
			if ( @unknown_stations == 1 ) {
				return ( undef,
					"Unbekannter Unterwegshalt: $unknown_stations[0]" );
			}
			elsif (@unknown_stations) {
				return ( undef,
					'Unbekannte Unterwegshalte: '
					  . join( ', ', @unknown_stations ) );
			}
		}
	}

	# Compare resolved station IDs, not the unparsed input (which may
	# contain a DS100, EVA or an explicit stop timestamp).
	my $has_start = grep { defined $_->[1] && $_->[1] == $dep_station->{eva} } @route;
	my $has_end = grep { defined $_->[1] && $_->[1] == $arr_station->{eva} } @route;
	unless ($has_start) {
		unshift @route, [$dep_station->{name}, $dep_station->{eva},
			{lat => $dep_station->{lat}, lon => $dep_station->{lon}}];
	}
	unless ($has_end) {
		push @route, [$arr_station->{name}, $arr_station->{eva},
			{lat => $arr_station->{lat}, lon => $arr_station->{lon}}];
	}
	# A same-station ride needs two separate occurrences, as before when
	# no explicit stop list was supplied.
	if (@route == 1 && $dep_station->{eva} == $arr_station->{eva}) {
		push @route, [$arr_station->{name}, $arr_station->{eva},
			{lat => $arr_station->{lat}, lon => $arr_station->{lon}}];
	}

	if ( $opt{json_route} ) {
		@route = @{ $opt{json_route} };
	}

	if (!$opt{lax} && !$opt{json_route}) {
		my ($start, $end) = route_indexes({
			route => \@route,
			from_name => $dep_station->{name}, from_eva => $dep_station->{eva},
			to_name => $arr_station->{name}, to_eva => $arr_station->{eva},
			sched_dep_ts => ($opt{sched_departure} ? $opt{sched_departure}->epoch : undef), rt_dep_ts => ($opt{rt_departure} ? $opt{rt_departure}->epoch : undef),
			sched_arr_ts => ($opt{sched_arrival} ? $opt{sched_arrival}->epoch : undef), rt_arr_ts => ($opt{rt_arrival} ? $opt{rt_arrival}->epoch : undef),
		});
		return (undef, 'Start und Ziel müssen in Fahrtrichtung im Fahrweg vorkommen.')
		  if $start < 0 || $end <= $start;
	}

	my $entry = {
		user_id             => $uid,
		train_type          => $opt{train_type},
		train_line          => $opt{train_line},
		train_no            => $opt{train_no},
		train_id            => $opt{train_id} // 'manual',
		checkin_station_id  => $dep_station->{eva},
		checkin_time        => $opt{checkin_time} // $now,
		dep_platform        => $opt{dep_platform},
		sched_departure     => $opt{sched_departure},
		real_departure      => $opt{rt_departure},
		checkout_station_id => $arr_station->{eva},
		checkout_time       => $opt{checkout_time} // $now,
		arr_platform        => $opt{arr_platform},
		sched_arrival       => $opt{sched_arrival},
		real_arrival        => $opt{rt_arrival},
		edited              => $opt{edited} // 0x3fff,
		visibility          => $opt{visibility},
		cancelled           => $opt{cancelled} ? 1 : 0,
		route               => JSON->new->encode( \@route ),
		backend_id          => $opt{backend_id},
	};

	if ( $opt{user_data} ) {
		$entry->{user_data} = JSON->new->encode( $opt{user_data} );
	}
	elsif ( $opt{comment} ) {
		$entry->{user_data}
		  = JSON->new->encode( { comment => $opt{comment} } );
	}

	if ( $opt{messages} ) {
		$entry->{messages} = JSON->new->encode( $opt{messages} );
	}

	my $journey_id = undef;
	eval {
		$journey_id
		  = $db->insert( 'journeys', $entry, { returning => 'id' } )
		  ->hash->{id};
	};

	if ($@) {
		$self->{log}->error("add_journey($uid): $@");
		return ( undef, 'add_journey failed: ' . $@ );
	}

	# We need lat/lon data in order to determine distances -- we could query
	# the stations table before inserting into journey, or we could just re-use
	# existing code paths. The latter is easier and only slightly slower.
	return (undef, 'Fahrtdistanz konnte nicht aktualisiert werden') unless $self->update_distances(
		db         => $db,
		uid        => $uid,
		journey_id => $journey_id
	);

	return ( $journey_id, undef );
}

sub set_manual_time_quality {
	my ( $self, %opt ) = @_;
	my $db      = $opt{db} // $self->{pg}->db;
	my $uid     = $opt{uid};
	my $quality = $opt{quality};
	my @ids     = @{ $opt{ids} // [] };

	return 0 if not @ids;
	return 0 if !defined $quality || $quality !~ m{^(?:actual|timetable|estimated)$};
	my $tx = $db->begin if $db->dbh->{AutoCommit};

	my $placeholders = join q{, }, ('?') x @ids;
	my $sql = qq{
		update journeys
		set user_data = (case
			when ? = 'actual' and user_data->>'time_quality' = 'actual'
				then coalesce(user_data, '{}'::jsonb)
			else coalesce(user_data, '{}'::jsonb) - 'time_comparison'
			end) || ?::jsonb
		where user_id = ?
			and train_id = 'manual'
			and id in (${placeholders})
		returning extract(epoch from real_departure)::bigint as departure_epoch
	};
	my @rows = $db->query(
		$sql,
		$quality,
		JSON->new->encode( { time_quality => $quality } ),
		$uid,
		@ids
	)->hashes->each;
	my %periods;
	for my $row (@rows) {
		my $ts = epoch_to_dt($row->{departure_epoch});
		next if $periods{$ts->strftime('%Y-%m')}++;
		$self->stats_cache->invalidate(ts => $ts, db => $db, uid => $uid);
	}
	$tx->commit if $tx;
	return scalar @rows;
}

sub update_distances {
	my ( $self, %opt ) = @_;
	my $db         = $opt{db} // $self->{pg}->db;
	my $tx = $db->begin if $db->dbh->{AutoCommit};
	my $uid        = $opt{uid};
	my $journey_id = $opt{journey_id};

	my $locked = $db->query('select id from journeys where id = ? and user_id = ? for update',
		$journey_id, $uid)->hash;
	return 0 unless $locked;

	my $journey = $self->get_single(
		db            => $db,
		uid           => $uid,
		journey_id    => $journey_id,
		with_polyline => 1
	);
	if ($journey) {
		my $ok = eval {
			my ( $km_polyline, $km_route, $km_beeline, $skip )
			  = $self->get_travel_distance($journey);

			my $rows = $db->update(
				'journeys',
				{
					# km_beeline is always returned. However, journeys may
					# start and end at the same stop, in which case it is 0.
					# Store this value literally.
					distance_beeline => defined $km_beeline
					? int( $km_beeline * 1e3 )
					: undef,

					# If km_polyline or km_route are 0, this indicates a lack
					# of polyline data / lack of geocoordinates for the route.
					# Store those as NULL values to indicate missing data.
					distance_route => $km_route ? int( $km_route * 1e3 )
					: undef,
					distance_polyline => $km_polyline
					? int( $km_polyline * 1e3 )
					: undef,
				},
				{
					id      => $journey_id,
					user_id => $uid,
				}
			)->rows;
			die 'Journey disappeared while updating distances' unless $rows == 1;
			1;
		};
		if (!$ok) {
			$self->{log}->error("update_distances($journey_id): $@");
			return 0;
		}
		$self->stats_cache->invalidate(
			ts => epoch_to_dt($journey->{rt_dep_ts}), db => $db, uid => $uid
		);
		$tx->commit if $tx;
		return 1;
	}
	return 0;
}

sub add_from_in_transit {
	my ( $self, %opt ) = @_;
	my $db      = $opt{db};
	my $journey = $opt{journey};

	if ( $journey->{train_id} eq 'manual' ) {
		$journey->{edited} = 0x3fff;
	}
	else {
		$journey->{edited} = 0;
	}

	delete $journey->{data};
	$journey->{checkout_time} = DateTime->now( time_zone => 'Europe/Berlin' );

	my $journey_id
	  = $db->insert( 'journeys', $journey, { returning => 'id' } )->hash->{id};

	die 'Could not update journey distances' unless $self->update_distances(
		db         => $db,
		uid        => $journey->{user_id},
		journey_id => $journey_id
	);

	return $journey_id;
}

sub update {
	my ($self, %opt) = @_;
	my $db = $opt{db} // $self->{pg}->db;
	my ($uid, $id) = @opt{qw(uid id)};
	my $tx = $db->begin if $db->dbh->{AutoCommit};
	return 'Journey not found' unless $db->query(
		'select id from journeys where user_id = ? and id = ? for update', $uid, $id
	)->hash;
	my $journey = $self->get_single(db => $db, uid => $uid, journey_id => $id,
		with_datetime => 1);
	return 'Journey not found' unless $journey;
	my %changes;
	my $edited = $journey->{edited} // 0;
	my $ok = eval {
		# Normalize manual copied timestamps and their quality before writing.
		if ($journey->{is_manual}) {
			my %fields = (sched_dep_ts => 'sched_departure', rt_dep_ts => 'rt_departure',
				sched_arr_ts => 'sched_arrival', rt_arr_ts => 'rt_arrival');
			my %epochs = map { $_ => $opt{$fields{$_}}->epoch }
				grep { exists $opt{$fields{$_}} } keys %fields;
			my $old_quality = ($journey->{user_data} // {})->{time_quality} // '';
			my $quality = $opt{time_quality} // $old_quality;
			die "Ungültige Zeitqualität.\n" if exists $opt{time_quality}
				&& $quality !~ /\A(?:actual|timetable|estimated|)\z/;
			if (%epochs || exists $opt{time_quality}) {
				my ($times, $data) = manual_time_edit($journey, \%epochs,
					$quality, $quality ne $old_quality);
				for my $key (keys %$times) {
					$opt{$fields{$key}} //= epoch_to_dt($times->{$key});
				}
				$journey->{user_data} = $data;
				$changes{user_data} = JSON->new->encode($data);
			}
		}
		elsif (exists $opt{time_quality}) {
			die "Zeitqualität kann nur bei manuellen Fahrten geändert werden.\n";
		}
		my %fresh = %$journey;
		my %stations;
		for my $field (
			['from_name', 'checkin_station_id', 0x0004, 'Startbahnhof'],
			['to_name', 'checkout_station_id', 0x0400, 'Zielbahnhof']
		) {
			my ($key, $column, $flag, $label) = @$field;
			next unless exists $opt{$key};
			my $station = $self->{stations}->search($opt{$key},
				backend_id => $journey->{backend_id}, db => $db);
			die "Unbekannter $label\n" unless $station;
			my $end = $key eq 'from_name' ? 'from' : 'to';
			$fresh{"${end}_eva"} = $station->{eva};
			$fresh{$key} = $station->{name};
			$stations{$end} = $station;
			$changes{$column} = $station->{eva};
			$edited |= $flag;
		}
		for my $field (
			['sched_departure', 'sched_departure', 0x0001],
			['rt_departure', 'real_departure', 0x0002],
			['sched_arrival', 'sched_arrival', 0x0100],
			['rt_arrival', 'real_arrival', 0x0200],
			['cancelled', 'cancelled', 0x0020]
		) {
			my ($key, $column, $flag) = @$field;
			next unless exists $opt{$key};
			$changes{$column} = $opt{$key};
			$edited |= $flag;
		}
		my $geometry_edit = exists $opt{route} || %stations;
		my $time_edit = 0;
		for my $pair ([sched_dep_ts => 'sched_departure'], [rt_dep_ts => 'rt_departure'],
			[sched_arr_ts => 'sched_arrival'], [rt_arr_ts => 'rt_arrival']) {
			if (exists $opt{$pair->[1]}) {
				$fresh{$pair->[0]} = $opt{$pair->[1]}->epoch;
				$time_edit = 1;
			}
		}
		if ($geometry_edit) {
			my @names = exists $opt{route} ? @{$opt{route}} : map { $_->[0] } @{$journey->{route}};
			# A manually entered two-stop route has no other passenger stops
			# to preserve. When only an endpoint is edited, update that stop
			# automatically. For longer routes require an explicit valid list.
			if (!exists $opt{route} && $journey->{is_manual} && @names == 2) {
				my ($start, $end) = $self->get_route_indexes($journey);
				if ($start == 0 && $end == 1) {
					$names[0] = $stations{from}{name} if $stations{from};
					$names[1] = $stations{to}{name} if $stations{to};
				}
			}
			die "Die Fahrt benötigt mindestens zwei Halte.\n" if @names < 2;
			die "Die Fahrt hat mehr als 199 Halte.\n" if @names > 199;
			if (exists $opt{route} || join("\n", @names) ne
				join("\n", map { $_->[0] } @{$journey->{route}})) {
				my %by_name = map { $_->{name} => $_ } $self->{stations}->get_by_names(
					backend_id => $journey->{backend_id}, names => \@names, db => $db);
				for my $station (values %stations) { $by_name{$station->{name}} = $station; }
				$fresh{route} = reconcile_route($journey->{route}, \@names, sub {
					my ($name) = @_;
					my $stop = $by_name{$name};
					die "Unbekannter Unterwegshalt: $name\n" unless $stop;
					return [$stop->{name}, $stop->{eva}, {lat => $stop->{lat}, lon => $stop->{lon}}];
				});
				$changes{route} = JSON->new->encode($fresh{route});
				$edited |= 0x0010;
			}
		}
		if ($time_edit && !$geometry_edit && $journey->{is_manual}) {
			my ($old_start, $old_end) = $self->get_route_indexes($journey);
			my ($new_start, $new_end) = $self->get_route_indexes(\%fresh);
			# A different already identifiable occurrence is a real change
			# of the ridden section, not a pure timetable shift.
			my $shifted = ($old_start >= 0 && $old_end > $old_start
				&& ($new_start < 0 || $new_end <= $new_start
					|| ($old_start == $new_start && $old_end == $new_end)))
			  ? shift_route_times($journey, \%fresh) : undef;
			if ($shifted) {
				$fresh{route} = $shifted;
				$changes{route} = JSON->new->encode($shifted);
			}
		}
		if ($geometry_edit || $time_edit) {
			my ($start, $end) = $self->get_route_indexes(\%fresh);
			# Reject a newly inconsistent list instead of saving a journey
			# which cannot be reconstructed or exported. An old invalid
			# route must not prevent ordinary time/comment repairs.
			my ($old_start, $old_end) = $self->get_route_indexes($journey);
			if (($geometry_edit || ($old_start >= 0 && $old_end > $old_start))
				&& ($start < 0 || $end <= $start)) {
				die "Start und Ziel müssen in Fahrtrichtung eindeutig im Fahrweg vorkommen. Bitte prüfe die Halteliste.\n";
			}
		}
		if (exists $opt{comment}) {
			$journey->{user_data}{comment} = $opt{comment};
			$changes{user_data} = JSON->new->encode($journey->{user_data});
		}
		die "Invalid update key\n" unless %changes;
		$changes{edited} = $edited;
		my $rows = $db->update('journeys', \%changes, {id => $id, user_id => $uid})->rows;
		die "Journey not found\n" unless $rows == 1;

		# An OSM track and its saved corrections describe a specific route and
		# ridden section. Do not retain it after a change to that signature.
		# Backend tracks and user-uploaded GPX data are not reconstructed
		# guesses and must not be discarded here. Keep the shared polyline row.
		if ($geometry_edit || $time_edit) {
			my $osm_track = $db->query(q{
				select p.id from journeys j join polylines p on p.id = j.polyline_id
				where j.user_id = ? and j.id = ? and p.source = 'osm'
			}, $uid, $id)->hash;
			if ($osm_track) {
				my $fresh = $self->get_single(db => $db, uid => $uid, journey_id => $id);
				die "Journey not found\n" unless $fresh;
				my $old_signature = route_signature($journey, $self->get_route_indexes($journey));
				my $new_signature = route_signature($fresh, $self->get_route_indexes($fresh));
				if (!defined $old_signature or !defined $new_signature
					or $old_signature ne $new_signature) {
					$self->set_polyline_id(db => $db, uid => $uid, journey_id => $id,
						polyline_id => undef, edited => $edited & ~0x0040);
				}
			}
		}

		# Recompute distances only once, after all changes. The current
		# period is invalidated by update_distances; moving the real
		# departure requires invalidating the old period as well.
		die "Could not update journey distances\n" unless
		  $self->update_distances(db => $db, uid => $uid, journey_id => $id);
		if (exists $opt{rt_departure}
			&& ($journey->{rt_departure}->year != $opt{rt_departure}->year
			    || $journey->{rt_departure}->month != $opt{rt_departure}->month)) {
			$self->stats_cache->invalidate(ts => $journey->{rt_departure}, db => $db, uid => $uid);
		}
		1;
	};
	if (!$ok) {
		$self->{log}->error("update($id): $@");
		return "update($id): $@";
	}
	$tx->commit if $tx;
	return undef;
}

sub delete {
	my ( $self, %opt ) = @_;

	my $uid            = $opt{uid};
	my $db             = $opt{db} // $self->{pg}->db;
	my $journey_id     = $opt{id};
	my $checkin_epoch  = $opt{checkin};
	my $checkout_epoch = $opt{checkout};
	my $tx = $db->begin if $db->dbh->{AutoCommit};
	return 'Journey not found' unless $db->query(
		'select id from journeys where user_id = ? and id = ? for update', $uid, $journey_id
	)->hash;

	my @journeys = $self->get(
		uid        => $uid,
		db         => $db,
		journey_id => $journey_id
	);
	if ( @journeys == 0 ) {
		return 'Journey not found';
	}
	my $journey = $journeys[0];

	# Double-check (comparing both ID and action epoch) to make sure we
	# are really deleting the right journey and the user isn't just
	# playing around with POST requests.
	if (   $journey->{id} != $journey_id
		or $journey->{checkin_ts} != $checkin_epoch
		or $journey->{checkout_ts} != $checkout_epoch )
	{
		return 'Invalid journey data';
	}

	my $rows;
	eval {
		$rows = $db->delete(
			'journeys',
			{
				user_id => $uid,
				id      => $journey_id,
			}
		)->rows;
	};

	if ($@) {
		$self->{log}->error("Delete($uid, $journey_id): $@");
		return 'DELETE failed: ' . $@;
	}

	if ( $rows == 1 ) {
		$self->stats_cache->invalidate(
			ts  => epoch_to_dt( $journey->{rt_dep_ts} ),
			db  => $db,
			uid => $uid
		);
		$tx->commit if $tx;
		return undef;
	}
	return sprintf( 'Deleted %d rows, expected 1', $rows );
}

# Used for undo (move journey entry to in_transit)
sub pop {
	my ( $self, %opt ) = @_;

	my $uid        = $opt{uid};
	my $db         = $opt{db};
	my $journey_id = $opt{journey_id};

	# Undo runs inside a transaction. Return the deleted version, rather
	# than reading a row that a concurrent correction could still change.
	my $journey = $db->query(q{
		delete from journeys where user_id = ? and id = ?
		returning *, extract(epoch from real_departure)::bigint as departure_epoch
	}, $uid, $journey_id)->hash;
	die 'Journey not found' unless $journey;
	$self->stats_cache->invalidate(
		ts => epoch_to_dt(delete $journey->{departure_epoch}), db => $db, uid => $uid);
	return $journey;
}

sub set_polyline {
	my ( $self, %opt ) = @_;

	my $uid      = $opt{uid};
	my $db       = $opt{db} // $self->{pg}->db;
	my $polyline = $opt{polyline};
	my $tx = $db->begin if $db->dbh->{AutoCommit};
	die 'Journey not found' unless $db->query(
		'select id from journeys where user_id = ? and id = ? for update',
		$uid, $opt{journey_id}
	)->hash;

	my $from_eva = $opt{from_eva};
	my $to_eva   = $opt{to_eva};
	my $source   = $opt{source} // 'backend';
	my $source_metadata = $opt{source_metadata}
	  ? JSON->new->encode( $opt{source_metadata} )
	  : undef;

	my $polyline_str = JSON->new->encode($polyline);

	my $pl_res = $db->select(
		'polylines',
		['id'],
		{
			origin_eva      => $from_eva,
			destination_eva => $to_eva,
			polyline        => $polyline_str,
			source          => $source,
			# Equal geometry must not silently acquire or lose another
			# journey's correction waypoints. JSONB compares semantically.
			source_metadata => $source_metadata,
		},
		{ limit => 1 }
	);

	my $polyline_id;
	if ( my $h = $pl_res->hash ) {
		$polyline_id = $h->{id};
	}
	else {
		$polyline_id = $db->insert(
			'polylines',
			{
				origin_eva      => $from_eva,
				destination_eva => $to_eva,
				polyline        => $polyline_str,
				source          => $source,
				source_metadata => $source_metadata
			},
			{ returning => 'id' }
		)->hash->{id};
	}
	if ($polyline_id) {
		$self->set_polyline_id(
			uid         => $uid,
			db          => $db,
			polyline_id => $polyline_id,
			journey_id  => $opt{journey_id},
			edited      => $opt{edited},
		);
	}

	die 'Could not update polyline distances' unless $self->update_distances(
		db         => $db,
		uid        => $uid,
		journey_id => $opt{journey_id}
	);
	$tx->commit if $tx;
}

# Reuse only an explicitly selected owned OSM journey, not a guessed
# historical route. The caller must be in the transaction creating the target.
sub reuse_osm_polyline {
	my ($self, %opt) = @_;
	my ($db, $uid, $from, $to) = @opt{qw(db uid source_id journey_id)};
	return 0 if not defined $from or $from !~ /\A[1-9][0-9]{0,9}\z/
	  or $from > 2147483647 or $from == $to;

	my $rows = $db->query(q{
		select j.id, j.polyline_id, p.source, p.source_metadata
		from journeys j left join polylines p on p.id = j.polyline_id
		where j.user_id = ? and j.id in (?, ?) and not j.cancelled
			and j.train_id = 'manual'
		order by j.id for update of j
	}, $uid, $from, $to)->expand->hashes->to_array;
	my %rows = map { $_->{id} => $_ } @$rows;
	return 0 if not $rows{$from} or not $rows{$to}
	  or ($rows{$from}{source} // '') ne 'osm' or $rows{$to}{polyline_id};

	my $previous = $self->get_single(db => $db, uid => $uid,
		journey_id => $from, with_polyline => 1);
	my $journey = $self->get_single(db => $db, uid => $uid,
		journey_id => $to, with_polyline => 1);
	return 0 if not $previous or not $journey;
	my ($old_start, $old_end) = $self->get_route_indexes($previous);
	my ($new_start, $new_end) = $self->get_route_indexes($journey);
	my $old_signature = route_signature($previous, $old_start, $old_end);
	my $new_signature = route_signature($journey, $new_start, $new_end);
	return 0 if not defined $old_signature or not defined $new_signature
	  or $old_signature ne $new_signature
	  or not ridden_coordinates($previous, $old_start, $old_end, ($rows{$from}{source_metadata} // {})->{route_scope});

	$self->set_polyline_id(db => $db, uid => $uid, journey_id => $to,
		polyline_id => $rows{$from}{polyline_id},
		edited => ($journey->{edited} // 0) | 0x0040);
	die 'Could not update reused polyline distances' unless
	  $self->update_distances(db => $db, uid => $uid, journey_id => $to);
	return 1;
}

sub set_polyline_id {
	my ( $self, %opt ) = @_;

	my $uid         = $opt{uid};
	my $db          = $opt{db} // $self->{pg}->db;
	my $polyline_id = $opt{polyline_id};
	my $journey_id  = $opt{journey_id};
	my $edited      = $opt{edited};

	$db->update(
		'journeys',
		{
			polyline_id => $polyline_id,
			edited      => $edited,
		},
		{
			user_id => $uid,
			id      => $opt{journey_id}
		}
	);
}

sub get {
	my ( $self, %opt ) = @_;

	my $uid = $opt{uid};

	# If get is called from inside a transaction, db
	# specifies the database handle performing the transaction.
	# Otherwise, we grab a fresh one.
	my $db = $opt{db} // $self->{pg}->db;

	my @select
	  = (
		qw(journey_id is_dbris is_iris is_hafas is_motis backend_name backend_id train_id train_type train_line train_no checkin_ts sched_dep_ts real_dep_ts delay_dep dep_eva dep_ds100 dep_name dep_platform dep_lat dep_lon checkout_ts sched_arr_ts real_arr_ts delay_arr arr_eva arr_ds100 arr_name arr_platform arr_lat arr_lon rt_duration sched_duration cancelled edited route messages user_data visibility effective_visibility distance_beeline distance_route distance_polyline)
	  );
	# HTML lists and annual summaries do not need route JSON or full
	# backend metadata. Full-detail, API and export callers keep the
	# original projection. Never combine a summary with geometry parsing.
	my $summary = $opt{summary} // '';
	if ($summary) {
		die 'Invalid journey summary options' if $summary !~ /\A(?:history|review)\z/
			|| $opt{verbose} || $opt{with_polyline} || $opt{with_route_datetime};
		@select = grep { $_ ne 'route' && $_ ne 'user_data'
			&& ($summary eq 'review' || $_ ne 'messages') } @select;
		if ($summary eq 'review') {
			push @select, \q{jsonb_build_object('time_quality',user_data->'time_quality',
				'time_comparison',user_data->'time_comparison','him_msg',user_data->'him_msg') as user_data};
		}
		else {
			push @select, \q{jsonb_build_object('time_quality',user_data->'time_quality',
				'time_comparison',user_data->'time_comparison','operator',user_data->'operator',
				'operators',user_data->'operators') as user_data};
		}
	}
	my %where = (
		user_id   => $uid,
		cancelled => 0
	);

	my $order_key = '-desc';
	if ( $opt{sort} and $opt{sort} eq 'asc' ) {
		$order_key = '-asc';
	}
	my %order = (
		order_by => [
			{ $order_key => $opt{sort_by} || 'real_dep_ts' },
			($opt{sort_by} // '') eq 'journey_id' ? () : { $order_key => 'journey_id' },
		]
	);

	if ( $opt{cancelled} ) {
		$where{cancelled} = 1;
	}

	if ( $opt{limit} ) {
		$order{limit} = $opt{limit};
	}

	if ( $opt{sched_dep_ts} ) {
		$where{sched_dep_ts} = $opt{sched_dep_ts};
	}

	if ( $opt{journey_id} ) {
		$where{journey_id} = $opt{journey_id};
		delete $where{cancelled};
	}
	elsif ( $opt{until} ) {
		# Calendar periods are half-open: [start, end).
		my @range = ($uid, $opt{until}->epoch);
		my $sql = 'select id from journeys where user_id = ? and real_departure < to_timestamp(?)';
		if ($opt{after}) {
			$sql .= ' and real_departure >= to_timestamp(?)';
			push @range, $opt{after}->epoch;
		}
		$where{journey_id} = { -in => \[$sql, @range] };
	}
	elsif ( $opt{after} and $opt{before} ) {
		$where{real_dep_ts}
		  = { -between => [ $opt{after}->epoch, $opt{before}->epoch, ] };
	}
	elsif ( $opt{after} ) {
		$where{real_dep_ts} = { '>=', $opt{after}->epoch };
	}
	elsif ( $opt{before} ) {
		$where{real_dep_ts} = { '<=', $opt{before}->epoch };
	}

	if ( $opt{sort_by} ) {
		$where{ $opt{sort_by} } = { '!=', undef };
	}

	if ( $opt{with_polyline} ) {
		push( @select, 'polyline' );
	}

	if ( $opt{with_track_presence} ) {
		# Match the reconstruction worker's notion of an existing track,
		# without transferring potentially large geometry JSON to Perl.
		push @select, \q{case when polyline is not null
			and polyline <> '[]'::jsonb then 1 else 0 end as has_track};
	}

	if ( $opt{min_visibility} ) {
		if ( $visibility_atoi{ $opt{min_visibility} } ) {
			$opt{min_visibility} = $visibility_atoi{ $opt{min_visibility} };
		}
		$where{effective_visibility} = { '>=', $opt{min_visibility} };
	}

	my @travels;

	my $res = $db->select( 'journeys_str', \@select, \%where, \%order );

	for my $entry ( $res->expand->hashes->each ) {

		my $ref = {
			id                => $entry->{journey_id},
			is_dbris          => $entry->{is_dbris},
			is_iris           => $entry->{is_iris},
			is_hafas          => $entry->{is_hafas},
			is_motis          => $entry->{is_motis},
			backend_name      => $entry->{backend_name},
			backend_id        => $entry->{backend_id},
			is_manual         => ( $entry->{train_id} // q{} ) eq 'manual' ? 1 : 0,
			type              => $entry->{train_type} =~ s{ \s+ $ }{}rx,
			line              => $entry->{train_line},
			no                => $entry->{train_no},
			from_eva          => $entry->{dep_eva},
			from_ds100        => $entry->{dep_ds100},
			from_name         => $entry->{dep_name},
			from_platform     => $entry->{dep_platform},
			from_latlon       => [ $entry->{dep_lat}, $entry->{dep_lon} ],
			checkin_ts        => $entry->{checkin_ts},
			sched_dep_ts      => $entry->{sched_dep_ts},
			rt_dep_ts         => $entry->{real_dep_ts},
			delay_dep         => $entry->{delay_dep},
			to_eva            => $entry->{arr_eva},
			to_ds100          => $entry->{arr_ds100},
			to_name           => $entry->{arr_name},
			to_platform       => $entry->{arr_platform},
			to_latlon         => [ $entry->{arr_lat}, $entry->{arr_lon} ],
			checkout_ts       => $entry->{checkout_ts},
			sched_arr_ts      => $entry->{sched_arr_ts},
			rt_arr_ts         => $entry->{real_arr_ts},
			delay_arr         => $entry->{delay_arr},
			sched_duration    => $entry->{sched_duration},
			rt_duration       => $entry->{rt_duration},
			distance_beeline  => $entry->{distance_beeline},
			distance_route    => $entry->{distance_route},
			distance_polyline => $entry->{distance_polyline},
			distance => $entry->{distance_polyline} // $entry->{distance_route}
			  // $entry->{distance_beeline},
			messages             => $entry->{messages},
			route                => $entry->{route},
			cancelled            => $entry->{cancelled},
			edited               => $entry->{edited},
			user_data            => $entry->{user_data},
			visibility           => $entry->{visibility},
			effective_visibility => $entry->{effective_visibility},
		};

		if ( $opt{with_visibility} ) {
			$ref->{visibility_str}
			  = $ref->{visibility}
			  ? $visibility_itoa{ $ref->{visibility} }
			  : 'default';
			$ref->{effective_visibility_str}
			  = $visibility_itoa{ $ref->{effective_visibility} };
		}

		if ( $opt{with_polyline} ) {
			$ref->{polyline} = $entry->{polyline};
		}

		if ( $opt{with_track_presence} ) {
			$ref->{has_track} = $entry->{has_track};
		}

		if ( $opt{with_datetime} ) {
			$ref->{checkin} = epoch_to_dt( $ref->{checkin_ts} ) unless $summary;
			$ref->{checkout} = epoch_to_dt( $ref->{checkout_ts} ) unless $summary;
			for my $side (qw(dep arr)) {
				my $name = $side eq 'dep' ? 'departure' : 'arrival';
				my ($plan, $real) = @{$ref}{"sched_${side}_ts", "rt_${side}_ts"};
				$ref->{"sched_$name"} = epoch_to_dt($plan);
				# HTML lists never mutate these dates. For copied timetable
				# times, avoid building a second identical DateTime object.
				$ref->{"rt_$name"} = $summary eq 'history' && ($plan // 0) == ($real // 0)
					? $ref->{"sched_$name"} : epoch_to_dt($real);
			}
		}
		if ( $opt{with_route_datetime} ) {
			for my $stop ( @{ $ref->{route} } ) {
				for my $k (qw(rt_arr rt_dep sched_arr sched_dep)) {
					if ( $stop->[2]{$k} ) {
						$stop->[2]{"${k}_dt"} = epoch_to_dt( $stop->[2]{$k} );
					}
				}
			}
		}

		if ( $opt{verbose} ) {
			( $ref->{route_dep_index}, $ref->{route_arr_index} )
			  = $self->get_route_indexes($ref);

			my $rename = $self->{renamed_station};
			for my $stop ( @{ $ref->{route} } ) {
				if ( $stop->[0] =~ m{^Betriebsstelle nicht bekannt (\d+)$} ) {
					if ( my $s
						= $self->{stations}
						->get_by_eva( $1, backend_id => $ref->{backend_id} ) )
					{
						$stop->[0] = $s->{name};
					}
				}
				if ( $rename->{ $stop->[0] } ) {
					$stop->[0] = $rename->{ $stop->[0] };
				}
			}
			my @parsed_messages;
			for my $message ( @{ $ref->{messages} // [] } ) {
				my ( $ts, $msg ) = @{$message};
				push( @parsed_messages, [ epoch_to_dt($ts), $msg ] );
			}
			$ref->{messages} = [ reverse @parsed_messages ];
		}
		if ($opt{verbose} || $summary eq 'review') {
			if ( defined $ref->{distance} ) {
				$ref->{km_route} = $ref->{distance} / 1e3;
			}
			if ( defined $ref->{distance_beeline} ) {
				$ref->{km_beeline} = $ref->{distance_beeline} / 1e3;
			}
			my $duration = $opt{verbose} && !$ref->{cancelled} ? journey_duration($ref)->{seconds} : undef;
			if ($duration) {
				for my $kind (qw(route beeline)) {
					$ref->{"kmh_$kind"} = $ref->{"km_$kind"} * 3600 / $duration
					  if defined $ref->{"km_$kind"};
				}
			}
		}

		push( @travels, $ref );
	}

	return @travels;
}

sub get_single {
	my ( $self, %opt ) = @_;

	$opt{cancelled} = 'any';
	my @journeys = $self->get(%opt);
	if ( @journeys == 0 ) {
		return undef;
	}

	return $journeys[0];
}

sub get_latest {
	my ( $self, %opt ) = @_;

	my $uid = $opt{uid};
	my $db  = $opt{db} // $self->{pg}->db;

	my $latest_successful = $db->select(
		'journeys_str',
		'*',
		{
			user_id   => $uid,
			cancelled => 0
		},
		{
			order_by => { -desc => 'real_dep_ts' },
			limit    => 1
		}
	)->expand->hash;

	if ($latest_successful) {
		$latest_successful->{visibility_str}
		  = $latest_successful->{visibility}
		  ? $visibility_itoa{ $latest_successful->{visibility} }
		  : 'default';
		$latest_successful->{effective_visibility_str}
		  = $visibility_itoa{ $latest_successful->{effective_visibility} };
	}

	my $latest = $db->select(
		'journeys_str',
		'*',
		{
			user_id => $uid,
		},
		{
			order_by => { -desc => 'journey_id' },
			limit    => 1
		}
	)->expand->hash;

	if ($latest) {
		$latest->{visibility_str}
		  = $latest->{visibility}
		  ? $visibility_itoa{ $latest->{visibility} }
		  : 'default';
		$latest->{effective_visibility_str}
		  = $visibility_itoa{ $latest->{effective_visibility} };
	}

	return ( $latest_successful, $latest );
}

sub get_oldest_ts {
	my ( $self, %opt ) = @_;
	my $uid = $opt{uid};
	my $db  = $opt{db} // $self->{pg}->db;

	my $res_h = $db->select(
		'journeys_str',
		['sched_dep_ts'],
		{
			user_id => $uid,
		},
		{
			limit    => 1,
			order_by => {
				-asc => 'real_dep_ts',
			},
		}
	)->hash;

	if ($res_h) {
		return epoch_to_dt( $res_h->{sched_dep_ts} );
	}
	return undef;
}

sub get_latest_checkout_latlon {
	my ( $self, %opt ) = @_;
	my $uid = $opt{uid};
	my $db  = $opt{db} // $self->{pg}->db;

	my $res_h = $db->select(
		'journeys_str',
		[ 'arr_lat', 'arr_lon', ],
		{
			user_id   => $uid,
			cancelled => 0
		},
		{
			limit    => 1,
			order_by => { -desc => 'journey_id' }
		}
	)->hash;

	if ( not $res_h ) {
		return;
	}

	return $res_h->{arr_lat}, $res_h->{arr_lon};

}

sub get_latest_checkout_ids {
	my ( $self, %opt ) = @_;
	my $uid = $opt{uid};
	my $db  = $opt{db} // $self->{pg}->db;

	my $res_h = $db->select(
		'journeys',
		[ 'checkout_station_id', 'backend_id', ],
		{
			user_id   => $uid,
			cancelled => 0
		},
		{
			limit    => 1,
			order_by => { -desc => 'real_departure' }
		}
	)->hash;

	if ( not $res_h ) {
		return;
	}

	return $res_h->{checkout_station_id}, $res_h->{backend_id};
}

sub get_latest_checkout_stations {
	my ( $self, %opt ) = @_;
	my $uid   = $opt{uid};
	my $db    = $opt{db}    // $self->{pg}->db;
	my $limit = $opt{limit} // 5;

	my $res = $db->select(
		'journeys_str',
		[
			'arr_name',        'arr_eva',
			'arr_external_id', 'train_id',
			'backend_id',      'backend_name',
			'is_dbris',        'is_efa',
			'is_hafas',        'is_motis'
		],
		{
			user_id   => $uid,
			cancelled => 0
		},
		{
			limit    => $limit,
			order_by => { -desc => 'journey_id' }
		}
	);

	if ( not $res ) {
		return;
	}

	my @ret;

	while ( my $row = $res->hash ) {
		my $entry = {
			name               => $row->{arr_name},
			eva                => $row->{arr_eva},
			external_id_or_eva => $row->{arr_external_id} // $row->{arr_eva},
			dbris              => $row->{is_dbris} ? $row->{backend_name} : 0,
			efa                => $row->{is_efa}   ? $row->{backend_name} : 0,
			hafas              => $row->{is_hafas} ? $row->{backend_name} : 0,
			motis              => $row->{is_motis} ? $row->{backend_name} : 0,
			backend_id         => $row->{backend_id},
		};
		if ( $row->{is_dbris} ) {
			$entry->{external_id_or_eva} = '@L=' . $row->{arr_eva};
		}
		push( @ret, $entry );
	}

	return @ret;
}

sub get_nav_years {
	my ( $self, %opt ) = @_;

	my $uid = $opt{uid};
	my $db  = $opt{db} // $self->{pg}->db;

	my $res = $db->query(q{
		select distinct extract(year from real_departure at time zone 'Europe/Berlin')::integer as year
		from journeys where user_id = ? order by year desc
	}, $uid);

	my @ret;
	for my $row ( $res->hashes->each ) {
		push( @ret, [ $row->{year}, $row->{year} ] );
	}
	return @ret;
}

# Period navigation displays only the number of journeys and distance. Compute
# these directly from the stored metres, not the full statistics cache (which
# also calculates duration, delay, interchange and overlap diagnostics).
# Retain a row for cancelled-only periods, but exclude them from the totals.
sub get_period_totals {
	my ( $self, %opt ) = @_;
	my $db = $opt{db} // $self->{pg}->db;
	my $part = defined $opt{year} ? 'month' : 'year';
	my @bind = ($opt{uid});
	my $sql = qq{
		select extract($part from real_departure at time zone 'Europe/Berlin')::integer as period,
			count(*) filter (where not cancelled) as num_trains,
			coalesce(sum(coalesce(distance_polyline, distance_route, distance_beeline))
				filter (where not cancelled), 0) / 1000.0 as km_route
		from journeys where user_id = ?
	};
	if (defined $opt{year}) {
		# Keep the range indexable and independent of the DB session timezone.
		$sql .= q{
			and real_departure >= (make_date(?::integer, 1, 1)::timestamp at time zone 'Europe/Berlin')
			and real_departure < (make_date(?::integer + 1, 1, 1)::timestamp at time zone 'Europe/Berlin')
		};
		push @bind, $opt{year}, $opt{year};
	}
	$sql .= ' group by period order by period desc';
	return $db->query($sql, @bind)->hashes->each;
}

sub get_years {
	my ( $self, %opt ) = @_;
	return map {
		[$_->{period}, $_->{period}, {num_trains => $_->{num_trains}, km_route => $_->{km_route}}]
	} $self->get_period_totals(uid => $opt{uid}, db => $opt{db});
}

sub get_months_for_year {
	my ( $self, %opt ) = @_;
	my $year = $opt{year};
	my @ret;

	for my $month ( 1 .. 12 ) {
		push @ret,
			[ sprintf( '%d/%02d', $year, $month ), $month_name[ $month - 1 ] ];
	}
	for my $row ($self->get_period_totals(%opt)) {
		$ret[$row->{period} - 1][2] = {
			num_trains => $row->{num_trains}, km_route => $row->{km_route}
		};
	}
	return @ret;
}

sub get_nav_months {
	my ( $self, %opt ) = @_;

	my $uid          = $opt{uid};
	my $db           = $opt{db} // $self->{pg}->db;
	my $filter_year  = $opt{year};
	my $filter_month = $opt{month};

	my $selected_index = undef;

	my $res = $db->query(q{
		select distinct to_char(real_departure at time zone 'Europe/Berlin', 'YYYY.MM') as yearmonth
		from journeys where user_id = ? order by yearmonth asc
	}, $uid);

	my @months;
	for my $row ( $res->hashes->each ) {
		my ( $year, $month ) = split( qr{[.]}, $row->{yearmonth} );
		push( @months, [ $year, $month ] );
		if ( $year == $filter_year and $month == $filter_month ) {
			$selected_index = $#months;
		}
	}

	# returns (previous entry, current month, next entry). if there is no
	# previous or next entry, the corresponding field is undef. Previous/next
	# entry is usually previous/next month, but may also have a distance of
	# more than one month if there are months without travels
	my @ret = ( undef, undef, undef );

	$ret[1] = [
		sprintf('%04d/%02d', $filter_year, $filter_month),
		$month_name[ $filter_month - 1 ] // $filter_month
	];

	if ( not defined $selected_index ) {
		return @ret;
	}

	if ( $selected_index > 0 and $months[ $selected_index - 1 ] ) {
		my ( $year, $month ) = @{ $months[ $selected_index - 1 ] };
		$ret[0] = [ "${year}/${month}", "${month}.${year}" ];
	}
	if ( $selected_index < $#months ) {
		my ( $year, $month ) = @{ $months[ $selected_index + 1 ] };
		$ret[2] = [ "${year}/${month}", "${month}.${year}" ];
	}

	return @ret;
}

sub sanity_check {
	my ( $self, $journey, $lax ) = @_;

	if ( defined $journey->{sched_duration}
		and $journey->{sched_duration} <= 0 )
	{
		return 'Die geplante Dauer dieser Fahrt ist ≤ 0.'
		  . ' Teleportation und Zeitreisen werden in diesem Universum nicht unterstützt.';
	}
	if ( defined $journey->{rt_duration}
		and $journey->{rt_duration} <= 0 )
	{
		return 'Die Dauer dieser Fahrt ist ≤ 0.'
		  . ' Teleportation und Zeitreisen werden in diesem Universum nicht unterstützt.';
	}
	if (    $journey->{sched_duration}
		and $journey->{sched_duration} > 60 * 60 * 72 )
	{
		return 'Die Fahrt ist länger als drei Tage.';
	}
	if (    $journey->{rt_duration}
		and $journey->{rt_duration} > 60 * 60 * 72 )
	{
		return 'Die Fahrt ist länger als drei Tage.';
	}
	if ( ($journey->{kmh_route} // 0) > 2000 or ($journey->{kmh_beeline} // 0) > 2000 ) {
		return 'Die berechnete Geschwindigkeit beträgt über 2000 km/h.'
		  . ' Das wirkt unrealistisch.';
	}
	if ( $journey->{route} and @{ $journey->{route} } > 199 ) {
		my $stop_count = @{ $journey->{route} };
		return "Die Fahrt hat $stop_count Unterwegshalte. "
		  . ' Stimmt das wirklich?';
	}
	if ( $journey->{edited} & 0x0010 and not $lax ) {
		my @unknown_stations = $self->{stations}->grep_unknown(
			backend_id => $journey->{backend_id},
			names      => [ map { $_->[0] } @{ $journey->{route} } ]
		);
		if (@unknown_stations) {
			return 'Unbekannte Station(en): ' . join( ', ', @unknown_stations );
		}
	}

	return undef;
}

sub get_route_indexes {
	my ( $self, $journey ) = @_;
	return route_indexes($journey);
}

sub get_travel_distance {
	my ( $self, $journey ) = @_;

	my $geo = GIS::Distance->new();
	my $distance_beeline = $geo->distance_metal(
		@{$journey->{from_latlon}}, @{$journey->{to_latlon}} );
	my ($start, $end) = $self->get_route_indexes($journey);
	@{$journey}{qw(route_dep_index route_arr_index)} = ($start, $end);
	delete @{$journey}{qw(poly_dep_index poly_arr_index)};
	return (0, 0, $distance_beeline) if $start < 0 || $end <= $start;

	my $distance_polyline = 0;
	if (my $indices = ride_polyline_indices($journey, $start, $end)) {
		@{$journey}{qw(poly_dep_index poly_arr_index)} = @$indices;
		my $polyline = $journey->{polyline};
		for my $i ($indices->[0] + 1 .. $indices->[1]) {
			$distance_polyline += $geo->distance_metal(
				$polyline->[$i-1][1], $polyline->[$i-1][0],
				$polyline->[$i][1], $polyline->[$i][0]
			);
		}
	}

	my @ride = @{$journey->{route}}[$start .. $end];
	my $distance_route = 0;
	# Missing coordinates outside the ridden section are irrelevant;
	# inside it, do not count a partial chain as the complete distance.
	if (!grep { !defined $_->[2]{lat} || !defined $_->[2]{lon} } @ride) {
		for my $i (1 .. $#ride) {
			$distance_route += $geo->distance_metal(
				$ride[$i-1][2]{lat}, $ride[$i-1][2]{lon},
				$ride[$i][2]{lat}, $ride[$i][2]{lon}
			);
		}
	}
	return ($distance_polyline, $distance_route, $distance_beeline);
}

sub grep_single {
	my ( $self, @journeys ) = @_;

	my %num_by_trip;
	for my $journey (@journeys) {
		if ( $journey->{from_name} and $journey->{to_name} ) {
			$num_by_trip{ $journey->{from_name} . '|' . $journey->{to_name} }
			  += 1;
		}
	}

	return
	  grep { $num_by_trip{ $_->{from_name} . '|' . $_->{to_name} } == 1 }
	  @journeys;
}

sub compute_review {
	my ( $self, $stats, $year, @journeys ) = @_;
	my $longest_km;
	my $longest_t;
	my $shortest_km;
	my $shortest_t;
	my $most_delayed;
	my $most_delay;
	my $most_undelay;
	my $num_cancelled = 0;
	my $message_count = 0;
	my %num_by_message;
	my %num_by_wrtype;
	my %num_by_linetype;
	my %num_by_service;
	my %num_by_stop;
	my %num_by_trip;

	if ( not $stats or not @journeys or $stats->{num_trains} == 0 ) {
		return;
	}

	my %review;

	for my $entry (@journeys) {
		my $journey = $entry;
		if ( $journey->{cancelled} ) {
			$num_cancelled += 1;
			next;
		}

		my %seen;
		my $timing = journey_timing($journey);
		# Work on a copy: the review must not mutate the exported journey.
		$journey = {%$journey, rt_duration => $timing->{duration},
			sched_duration => $timing->{scheduled},
			delay_dep => $timing->{delay_dep}, delay_arr => $timing->{delay_arr}};

		if ( $journey->{rt_duration} and $journey->{rt_duration} > 0 ) {
			if ( not $longest_t
				or $journey->{rt_duration} > $longest_t->{rt_duration} )
			{
				$longest_t = $journey;
			}
			if ( not $shortest_t
				or $journey->{rt_duration} < $shortest_t->{rt_duration} )
			{
				$shortest_t = $journey;
			}
		}

		if ( $journey->{km_route} ) {
			if ( not $longest_km
				or $journey->{km_route} > $longest_km->{km_route} )
			{
				$longest_km = $journey;
			}
			if ( not $shortest_km
				or $journey->{km_route} < $shortest_km->{km_route} )
			{
				$shortest_km = $journey;
			}
		}

		if ( $journey->{messages} and @{ $journey->{messages} } ) {
			for my $message ( @{ $journey->{messages} } ) {
				if ( not $seen{ $message->[1] } ) {
					$num_by_message{ $message->[1] } += 1;
					$seen{ $message->[1] } = 1;
				}
			}
		}
		my $him = ($journey->{user_data} // {})->{him_msg} // [];
		if (@$him)
		{
			for my $message (@$him) {
				if ( not $seen{ $message->{lead} } ) {
					$num_by_message{ $message->{lead} } += 1;
					$seen{ $message->{lead} } = 1;
				}
			}
		}

		$message_count++ if keys %seen;

		if ( $journey->{type} ) {
			$num_by_linetype{ $journey->{type} } += 1;
		}
		my $service = train_label($journey);
		$num_by_service{$service}++ if length $service;

		if ( $journey->{from_name} ) {
			$num_by_stop{ $journey->{from_name} } += 1;
		}
		if ( $journey->{to_name} ) {
			$num_by_stop{ $journey->{to_name} } += 1;
		}
		if ( $journey->{from_name} and $journey->{to_name} ) {
			$num_by_trip{ $journey->{from_name} . '|' . $journey->{to_name} }
			  += 1;
		}


		if ( $journey->{delay_arr} and $journey->{delay_arr} > 0 ) {
			if ( not $most_delayed
				or $journey->{delay_arr} > $most_delayed->{delay_arr} )
			{
				$most_delayed = $journey;
			}
		}

		if (    defined $journey->{delay_dep}
			and defined $journey->{delay_arr}
			and $journey->{rt_duration}
			and $journey->{sched_duration}
			and $journey->{rt_duration} > 0
			and $journey->{sched_duration} > 0 )
		{
			my $slowdown = $journey->{rt_duration} - $journey->{sched_duration};
			my $speedup  = -$slowdown;
			if ($slowdown > 0 && (!$most_delay || $slowdown >
				($most_delay->{rt_duration} - $most_delay->{sched_duration}))) {
				$most_delay = $journey;
			}
			if ($speedup > 0 && (!$most_undelay || $speedup >
				($most_undelay->{sched_duration} - $most_undelay->{rt_duration}))) {
				$most_undelay = $journey;
			}
		}
	}

	my @linetypes = sort { $b->[1] <=> $a->[1] || $a->[0] cmp $b->[0] }
	  map { [ $_, $num_by_linetype{$_} ] } keys %num_by_linetype;
	my @stops = sort { $b->[1] <=> $a->[1] || $a->[0] cmp $b->[0] }
	  map { [ $_, $num_by_stop{$_} ] } keys %num_by_stop;
	my @trips = sort { $b->[1] <=> $a->[1] || $a->[0] cmp $b->[0] }
	  map { [ $_, $num_by_trip{$_} ] } keys %num_by_trip;

	my @reasons = sort { $b->[1] <=> $a->[1] || $a->[0] cmp $b->[0] }
	  map { [ $_, $num_by_message{$_} ] } keys %num_by_message;


	my @services = sort { $b->[1] <=> $a->[1] || $a->[0] cmp $b->[0] }
		map { [$_, $num_by_service{$_}] } keys %num_by_service;
	$review{top_stations} = [@stops[0 .. ($#stops < 4 ? $#stops : 4)]];
	$review{top_services} = [@services[0 .. ($#services < 4 ? $#services : 4)]];
	$review{top_connections} = [
		map { [split(/\|/, $_->[0], 2), $_->[1]] }
		@trips[0 .. ($#trips < 4 ? $#trips : 4)]
	];

	$review{num_stops} = scalar @stops;
	$review{km_circle} = $stats->{km_route} / 40030;
	$review{km_diag}   = $stats->{km_route} / 12742;

	my $days_in_year = 365 + ($year % 4 == 0 && ($year % 100 != 0 || $year % 400 == 0) ? 1 : 0);
	$review{trains_per_day} = sprintf( '%.1f', $stats->{num_trains} / $days_in_year );
	$review{km_route}       = sprintf( '%.0f', $stats->{km_route} );
	$review{km_beeline}     = sprintf( '%.0f', $stats->{km_beeline} );
	$review{km_circle_h}    = sprintf( '%.1f', $review{km_circle} );
	$review{km_diag_h}      = sprintf( '%.1f', $review{km_diag} );

	$review{trains_per_day} =~ tr{.}{,};
	$review{km_circle_h}    =~ tr{.}{,};
	$review{km_diag_h}      =~ tr{.}{,};

	my $min_total = $stats->{min_travel_real} + $stats->{min_interchange_real};
	$review{traveling_min_total} = $min_total;
	$review{traveling_percentage_year}
	  = sprintf( "%.1f%%", $min_total * 100 / ($days_in_year * 1440) );
	$review{traveling_percentage_year} =~ tr{.}{,};
	$review{traveling_time_year} = $min_total;

	if (@linetypes) {
		$review{typical_type_1} = $linetypes[0][0];
	}
	if ( @linetypes > 1 ) {
		$review{typical_type_2} = $linetypes[1][0];
	}
	if ( @stops >= 3 ) {
		my $desc = q{};
		$review{typical_stops_3} = [ $stops[0][0], $stops[1][0], $stops[2][0] ];
	}
	elsif ( @stops == 2 ) {
		$review{typical_stops_2} = [ $stops[0][0], $stops[1][0] ];
	}
	$review{typical_time} = $stats->{num_duration_known}
	  ? $stats->{min_travel_real} / $stats->{num_duration_known} : undef;
	$review{typical_km} = $stats->{num_distance_known}
	  ? sprintf('%.0f', $stats->{km_route} / $stats->{num_distance_known}) : undef;
	$review{typical_kmh} = $stats->{min_timed_distance} > 0
	  ? sprintf('%.0f', $stats->{timed_km} / ($stats->{min_timed_distance} / 60)) : undef;
	$review{typical_delay_dep} = $stats->{num_delay_dep}
	  ? sprintf('%.0f', $stats->{delay_dep} / $stats->{num_delay_dep}) : undef;
	$review{typical_delay_arr} = $stats->{num_delay_arr}
	  ? sprintf('%.0f', $stats->{delay_arr} / $stats->{num_delay_arr}) : undef;

	if ($longest_t) {
		$review{longest_t_min}    = $longest_t->{rt_duration} / 60;
		$review{longest_t_type}   = $longest_t->{type};
		$review{longest_t_lineno} = $longest_t->{line} // $longest_t->{no};
		$review{longest_t_from}   = $longest_t->{from_name};
		$review{longest_t_to}     = $longest_t->{to_name};
		$review{longest_t_label} = train_label($longest_t);
		$review{longest_t_id}     = $longest_t->{id};
	}

	if ($longest_km) {
		$review{longest_km_km}     = sprintf( '%.0f', $longest_km->{km_route} );
		$review{longest_km_type}   = $longest_km->{type};
		$review{longest_km_lineno} = $longest_km->{line} // $longest_km->{no};
		$review{longest_km_from}   = $longest_km->{from_name};
		$review{longest_km_to}     = $longest_km->{to_name};
		$review{longest_km_label} = train_label($longest_km);
		$review{longest_km_id}     = $longest_km->{id};
	}

	if ($shortest_t) {
		$review{shortest_t_min}    = $shortest_t->{rt_duration} / 60;
		$review{shortest_t_type}   = $shortest_t->{type};
		$review{shortest_t_lineno} = $shortest_t->{line} // $shortest_t->{no};
		$review{shortest_t_from}   = $shortest_t->{from_name};
		$review{shortest_t_to}     = $shortest_t->{to_name};
		$review{shortest_t_label} = train_label($shortest_t);
		$review{shortest_t_id}     = $shortest_t->{id};
	}

	if ($shortest_km) {
		$review{shortest_km_m}
		  = sprintf( '%.0f', $shortest_km->{km_route} * 1000 );
		$review{shortest_km_type}   = $shortest_km->{type};
		$review{shortest_km_lineno} = $shortest_km->{line}
		  // $shortest_km->{no};
		$review{shortest_km_from} = $shortest_km->{from_name};
		$review{shortest_km_to}   = $shortest_km->{to_name};
		$review{shortest_km_label} = train_label($shortest_km);
		$review{shortest_km_id}   = $shortest_km->{id};
	}

	if ($most_delayed) {
		$review{most_delayed_type}      = $most_delayed->{type};
		$review{most_delayed_delay_dep} = $most_delayed->{delay_dep};
		$review{most_delayed_delay_arr} = $most_delayed->{delay_arr};
		$review{most_delayed_lineno}    = $most_delayed->{line}
		  // $most_delayed->{no};
		$review{most_delayed_from} = $most_delayed->{from_name};
		$review{most_delayed_to}   = $most_delayed->{to_name};
		$review{most_delayed_id}   = $most_delayed->{id};
	}

	if ($most_delay) {
		$review{most_delay_type}       = $most_delay->{type};
		$review{most_delay_delay_dep}  = $most_delay->{delay_dep};
		$review{most_delay_delay_arr}  = $most_delay->{delay_arr};
		$review{most_delay_sched_time} = $most_delay->{sched_duration} / 60;
		$review{most_delay_real_time}  = $most_delay->{rt_duration} / 60;
		$review{most_delay_delta}
		  = ( $most_delay->{rt_duration} - $most_delay->{sched_duration} ) / 60;
		$review{most_delay_lineno} = $most_delay->{line} // $most_delay->{no};
		$review{most_delay_from}   = $most_delay->{from_name};
		$review{most_delay_to}     = $most_delay->{to_name};
		$review{most_delay_id}     = $most_delay->{id};
	}

	if ($most_undelay) {
		$review{most_undelay_type}       = $most_undelay->{type};
		$review{most_undelay_delay_dep}  = $most_undelay->{delay_dep};
		$review{most_undelay_delay_arr}  = $most_undelay->{delay_arr};
		$review{most_undelay_sched_time} = $most_undelay->{sched_duration} / 60;
		$review{most_undelay_real_time}  = $most_undelay->{rt_duration} / 60;
		$review{most_undelay_delta}
		  = ( $most_undelay->{sched_duration} - $most_undelay->{rt_duration} )
		  / 60;
		$review{most_undelay_lineno} = $most_undelay->{line}
		  // $most_undelay->{no};
		$review{most_undelay_from} = $most_undelay->{from_name};
		$review{most_undelay_to}   = $most_undelay->{to_name};
		$review{most_undelay_id}   = $most_undelay->{id};
	}

	$review{issue_percent}
	  = sprintf( '%.0f%%', $message_count * 100 / $stats->{num_trains} );
	for my $i ( 0 .. 2 ) {
		if ( $reasons[$i] ) {
			my $p = 'issue' . ( $i + 1 );
			$review{"${p}_count"} = $reasons[$i][1];
			$review{"${p}_text"}  = $reasons[$i][0];
		}
	}

	$review{cancel_count} = $num_cancelled;
	$review{fgr_percent} = $stats->{num_delay_arr}
	  ? $stats->{num_hour_delay} * 100 / $stats->{num_delay_arr} : 0;
	$review{fgr_percent_h} = sprintf('%.1f%%', $review{fgr_percent});
	$review{fgr_percent_h} =~ tr{.}{,};
	if ($stats->{num_delay_both}) {
		$review{punctual_percent} = $stats->{num_punctual} * 100 / $stats->{num_delay_both};
		$review{punctual_percent_h} = sprintf('%.1f%%', $review{punctual_percent});
		$review{punctual_percent_h} =~ tr{.}{,};
	}

	my $top_trip_count    = 0;
	my $single_trip_count = 0;
	for my $i ( 0 .. 3 ) {
		if ( $trips[$i] ) {
			my ( $from, $to ) = split( qr{[|]}, $trips[$i][0] );
			my $found = 0;
			for my $j ( 0 .. $#{ $review{top_trips} } ) {
				if (    $review{top_trips}[$j][0] eq $to
					and $review{top_trips}[$j][2] eq $from )
				{
					$review{top_trips}[$j][1] = '↔';
					$found = 1;
					last;
				}
			}
			if ( not $found ) {
				push( @{ $review{top_trips} }, [ $from, '→', $to ] );
			}
			$top_trip_count += $trips[$i][1];
		}
	}

	for my $trip (@trips) {
		if ( $trip->[1] == 1 ) {
			$single_trip_count += 1;
			if ( @{ $review{single_trips} // [] } < 3 ) {
				push(
					@{ $review{single_trips} },
					[ split( qr{[|]}, $trip->[0] ) ]
				);
			}
		}
	}

	$review{top_trip_count} = $top_trip_count;
	$review{top_trip_percent_h}
	  = sprintf( '%.1f%%', $top_trip_count * 100 / $stats->{num_trains} );
	$review{top_trip_percent_h} =~ tr{.}{,};

	$review{single_trip_count} = $single_trip_count;
	$review{single_trip_percent_h}
	  = sprintf( '%.1f%%', $single_trip_count * 100 / $stats->{num_trains} );
	$review{single_trip_percent_h} =~ tr{.}{,};

	return \%review;
}

sub compute_stats {
	my ($self, @journeys) = @_;
	return summarize_journeys(
		sub { epoch_to_dt($_[0])->strftime('%d.%m.%Y %H:%M') }, @journeys
	);
}

# Monthly/yearly totals need no route JSON, geometry, station joins or
# DateTime objects per journey. Use the existing (user_id, real_departure)
# index directly, and keep the full model only for the year-in-review.
sub get_stat_entries {
	my ($self, $db, $uid, $start, $end) = @_;
	my $sql = q{
		select j.id, j.train_type as type, j.train_line as line, j.train_no as "no",
			b.motis as is_motis, j.cancelled, j.train_id = 'manual' as is_manual,
			extract(epoch from j.sched_departure)::bigint as sched_dep_ts,
			extract(epoch from j.sched_arrival)::bigint as sched_arr_ts,
			extract(epoch from j.real_departure)::bigint as rt_dep_ts,
			extract(epoch from j.real_arrival)::bigint as rt_arr_ts,
			coalesce(j.distance_polyline, j.distance_route, j.distance_beeline) / 1000.0 as km_route,
			j.distance_beeline / 1000.0 as km_beeline,
			j.user_data->>'time_quality' as time_quality,
			j.user_data->'time_comparison'->>'dep' as comparison_dep,
			j.user_data->'time_comparison'->>'arr' as comparison_arr
		from journeys j left join backends b on b.id = j.backend_id
		where j.user_id = ? and not j.cancelled
	};
	my @bind = ($uid);
	if ($start && $end) {
		$sql .= ' and j.real_departure >= to_timestamp(?) and j.real_departure < to_timestamp(?)';
		push @bind, $start->epoch, $end->epoch;
	}
	$sql .= ' order by j.real_departure desc, j.id desc';
	my @entries = $db->query($sql, @bind)->hashes->each;
	for my $entry (@entries) {
		$entry->{type} =~ s/\s+$//;
		$entry->{user_data} = {
			time_quality => delete $entry->{time_quality},
			time_comparison => {
				dep => delete $entry->{comparison_dep},
				arr => delete $entry->{comparison_arr},
			},
		};
	}
	return @entries;
}

# Rank the same slim timestamp records used by statistics. Only resolve
# station names and build DateTime objects for the displayed top 100 rides.
sub get_ranked {
	my ($self, %opt) = @_;
	my $db = $opt{db} // $self->{pg}->db;
	my @ranked = rank_history($opt{sort_by}, $opt{sort},
		$self->get_stat_entries($db, $opt{uid}));
	return unless @ranked;

	my %destinations = map { $_->{journey_id} => $_->{arr_name} }
		$db->select('journeys_str', [qw(journey_id arr_name)], {
			user_id => $opt{uid}, cancelled => 0,
			journey_id => {-in => [map { $_->{id} } @ranked]},
		})->hashes->each;
	for my $journey (@ranked) {
		$journey->{to_name} = $destinations{$journey->{id}};
		$journey->{sched_departure} = epoch_to_dt(
			$journey->{sched_dep_ts} || $journey->{rt_dep_ts});
	}
	return grep { exists $destinations{$_->{id}} } @ranked;
}

sub get_stats {
	my ( $self, %opt ) = @_;
	if ( $opt{cancelled} ) {
		$self->{log}->warn('get_journey_stats called with illegal option cancelled => 1');
		return {};
	}
	my $uid   = $opt{uid};
	my $db    = $opt{db} // $self->{pg}->db;
	my $year  = $opt{year} // 0;
	my $month = $opt{month} // 0;
	my %cache_key = (uid => $uid, db => $db, year => $year, month => $month);

	if (!$opt{review}) {
		my $cached = $self->stats_cache->get(%cache_key);
		return $cached if $cached;
	}
	# On a cache miss, wait for an in-progress mutation and recheck. Normal
	# reads are MVCC snapshots, so holding this lock never waits on a
	# locked journey row. The writer invalidates after modifying the row.
	my $tx = $db->begin if $db->dbh->{AutoCommit};
	$self->stats_cache->lock_user($db, $uid);
	if (!$opt{review}) {
		my $cached = $self->stats_cache->get(%cache_key);
		if ($cached) {
			$tx->commit if $tx;
			return $cached;
		}
	}

	my ($start, $end);
	if ($year) {
		$start = DateTime->new(time_zone => 'Europe/Berlin',
			year => $year, month => $month || 1, day => 1);
		$end = $start->clone;
		$month ? $end->add(months => 1) : $end->add(years => 1);
	}
	my @journeys = $opt{review}
	  ? $self->get(db => $db, uid => $uid, cancelled => 0, summary => 'review',
		after => $start, until => $end)
	  : $self->get_stat_entries($db, $uid, $start, $end);
	my $stats = $self->compute_stats(@journeys);
	$self->stats_cache->add(%cache_key, stats => $stats);
	if ($opt{review}) {
		my @cancelled = $self->get(db => $db, uid => $uid, cancelled => 1,
			summary => 'history', after => $start, until => $end);
		$tx->commit if $tx;
		return ($stats, $self->compute_review($stats, $year, @journeys, @cancelled));
	}
	$tx->commit if $tx;
	return $stats;
}

sub get_latest_dest_ids {
	my ( $self, %opt ) = @_;

	my $uid = $opt{uid};
	my $db  = $opt{db} // $self->{pg}->db;

	if (
		my ( $id, $backend_id ) = $self->{in_transit}->get_checkout_ids(
			uid => $uid,
			db  => $db
		)
	  )
	{
		return ( $id, $backend_id );
	}

	return $self->get_latest_checkout_ids(
		uid => $uid,
		db  => $db
	);
}

sub get_frequent_backend_ids {
	my ( $self, %opt ) = @_;

	my $uid       = $opt{uid};
	my $threshold = $opt{threshold}
	  // DateTime->now( time_zone => 'Europe/Berlin' )->subtract( months => 4 );
	my $limit = $opt{limit} // 5;
	my $db    = $opt{db} //= $self->{pg}->db;

	my $res = $db->select(
		'journeys',
		'count(*) as count, backend_id',
		{
			user_id        => $uid,
			real_departure => { '>', $threshold },
		},
		{
			group_by => ['backend_id'],
			order_by => { -desc => 'count' },
			limit    => $limit,
		}
	);

	my @backend_ids = $res->hashes->map( sub { shift->{backend_id} } )->each;

	return @backend_ids;
}

# Returns a listref of {eva, name} hashrefs for the specified backend.
sub get_connection_targets {
	my ( $self, %opt ) = @_;

	my $uid       = $opt{uid};
	my $threshold = $opt{threshold}
	  // DateTime->now( time_zone => 'Europe/Berlin' )->subtract( months => 4 );
	my $db         = $opt{db} //= $self->{pg}->db;
	my $min_count  = $opt{min_count} // 3;
	my $backend_id = $opt{backend_id};
	my $dest_id    = $opt{eva};
	my $exclude_id = $opt{exclude};

	$self->{log}->debug(
"get_connection_targets(uid => $uid, backend_id => $backend_id, dest_id => $dest_id)"
	);

	if ( $opt{destination_name} ) {
		return {
			eva  => $opt{eva},
			name => $opt{destination_name}
		};
	}

	if ( not $dest_id ) {
		( $dest_id, $backend_id ) = $self->get_latest_dest_ids(%opt);
	}

	if ( not $dest_id ) {
		return;
	}

	my $dest_ids = [
		$dest_id,
		$self->{stations}->get_meta(
			eva        => $dest_id,
			backend_id => $backend_id,
		)
	];

	my $res = $db->select(
		'journeys',
		'count(checkout_station_id) as count, checkout_station_id as dest',
		{
			user_id            => $uid,
			checkin_station_id => $dest_ids,
			real_departure     => { '>', $threshold },
			backend_id         => $opt{backend_id},
		},
		{
			group_by => ['checkout_station_id'],
			order_by => { -desc => 'count' }
		}
	);
	my @all_destinations = $res->hashes->each;
	my @destinations;

	while ( not @destinations and $min_count > 0 ) {
		@destinations = map { $_->{dest} }
		  grep { $_->{count} >= $min_count } @all_destinations;
		$min_count--;
	}

	@destinations = $self->{stations}->get_by_evas(
		backend_id => $opt{backend_id},
		evas       => [@destinations]
	);
	if ( defined $exclude_id ) {
		@destinations = grep { $_->{eva} != $exclude_id } @destinations;
	}
	return @destinations;
}

sub update_visibility {
	my ( $self, %opt ) = @_;

	my $uid = $opt{uid};
	my $db  = $opt{db} // $self->{pg}->db;

	my $visibility;

	if ( $opt{visibility} and $visibility_atoi{ $opt{visibility} } ) {
		$visibility = $visibility_atoi{ $opt{visibility} };
	}

	$db->update(
		'journeys',
		{ visibility => $visibility },
		{
			user_id => $uid,
			id      => $opt{id}
		}
	);
}

1;
