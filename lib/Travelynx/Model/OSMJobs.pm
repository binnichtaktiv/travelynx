package Travelynx::Model::OSMJobs;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;
use JSON::PP ();
use Travelynx::Helper::TrainLabel qw(train_label);
use Travelynx::Helper::OSMConfig qw(graph_generation);

use constant MAX_FAILURE_DETAILS => 100;

sub new {
	my ( $class, %opt ) = @_;
	return bless \%opt, $class;
}

sub latest {
	my ( $self, $uid ) = @_;
	my $db = $self->{pg}->db;
	my $job = $db->query(
		q{
			select id, status, total, processed, succeeded, skipped, failed,
				message, created_at, started_at, updated_at, finished_at,
				failure_details, nightly_date
			from osm_reconstruction_jobs
			where user_id = ? and correction_journey_id is null
			order by id desc
			limit 1
		}, $uid
	)->expand->hash;
	return undef unless $job;

	# Read live display data (no geometry) in one user-scoped query.
	# Deleted journeys retain their historical error but no live link.
	my $details = $job->{failure_details} // [];
	my @ids = map { $_->{journey_id} } @$details;
	if (@ids) {
		my $rows = $db->query(q{
			select journey_id, train_type as type, train_line as line,
				train_no as no, dep_name, arr_name,
				to_char(to_timestamp(coalesce(real_dep_ts, sched_dep_ts))
					at time zone 'Europe/Berlin', 'DD.MM.YYYY') as departure_date
			from journeys_str
			where user_id = ? and journey_id in (
		} . join(',', ('?') x @ids) . ')', $uid, @ids)->hashes->to_array;
		my %journeys = map { $_->{journey_id} => $_ } @$rows;
		for my $failure (@$details) {
			my $journey = $journeys{$failure->{journey_id}} or next;
			$failure->{journey} = {
				train => train_label($journey),
				date => $journey->{departure_date},
				from => $journey->{dep_name},
				to => $journey->{arr_name},
			};
		}
	}
	return $job;
}

# Include every input used to select the ridden section or routing profile.
# This is an invalidation fingerprint, not an authentication hash.
use constant ROUTE_KEY => q{md5(jsonb_build_array(j.route, j.train_type, j.train_line,
	j.backend_id, j.checkin_station_id, j.checkout_station_id,
	extract(epoch from j.sched_departure), extract(epoch from j.real_departure),
	extract(epoch from j.sched_arrival), extract(epoch from j.real_arrival))::text)};

# Called under the same processing lock as claim_next. The date comes
# from the DB clock in Europe/Berlin, not the container's local timezone.
# The optional epoch is for deterministic tests on an isolated database.
# The partial active-job index AND nightly index prevent duplicates.
sub enqueue_nightly {
	my ($self, $db, $epoch, $graph) = @_;
	$graph //= graph_generation();
	return 0 + $db->query(q{
		with local_clock as (
			select coalesce(to_timestamp(?::double precision), statement_timestamp())
				at time zone 'Europe/Berlin' as ts
		)
		insert into osm_reconstruction_jobs (user_id, nightly_date)
		select distinct j.user_id, c.ts::date
		from local_clock c
		join journeys j on not j.cancelled
		left join polylines p on p.id = j.polyline_id
		where c.ts::time >= time '03:00' and c.ts::time < time '06:00'
			and (p.polyline is null or p.polyline = '[]'::jsonb)
			and upper(btrim(coalesce(j.train_type, ''))) not in
				('BUS','B','SEV','FERRY','FÄHRE','SHIP')
			and not exists (
				select 1 from osm_reconstruction_retry r
				where r.journey_id = j.id and r.graph_key = ?
					and r.route_key = } . ROUTE_KEY . q{
					and r.retry_after > (c.ts at time zone 'Europe/Berlin')
			)
			and not exists (
				select 1 from osm_reconstruction_jobs active
				where active.user_id = j.user_id and active.status in ('queued','running')
			)
			and not exists (
				select 1 from osm_reconstruction_jobs previous
				where previous.user_id = j.user_id and previous.nightly_date = c.ts::date
			)
		on conflict do nothing
	}, $epoch, $graph)->rows;
}

# The partial unique index from schema v77 is the authority on whether
# a user already has an active job. No separate check/insert race.
sub enqueue {
	my ( $self, $uid ) = @_;
	return $self->{pg}->db->query(
		q{
			insert into osm_reconstruction_jobs (user_id) values (?)
			on conflict (user_id) where status in ('queued', 'running')
			do nothing returning id
		}, $uid
	)->hash;
}

# All correction operations are scoped to both the user and the journey.
sub latest_correction {
	my ($self, $uid, $journey_id, $db, $lock) = @_;
	$db //= $self->{pg}->db;
	return $db->query(
		q{
			select id, status, message, correction_request, correction_preview
			from osm_reconstruction_jobs
			where user_id = ? and correction_journey_id = ?
			order by id desc limit 1
		} . ($lock ? ' for update' : ''), $uid, $journey_id
	)->expand->hash;
}

# Caller holds the journey row lock and owns the transaction.
sub enqueue_correction {
	my ($self, $db, $uid, $journey_id, $request) = @_;
	my $job = $db->query(
		q{
			insert into osm_reconstruction_jobs
				(user_id, correction_journey_id, correction_request, total)
			values (?, ?, ?::jsonb, 1)
			on conflict (user_id) where status in ('queued', 'running')
			do nothing returning id
		}, $uid, $journey_id, JSON::PP->new->encode($request)
	)->hash;
	if ($job) {
		# Bound draft storage: keep only the latest correction for this journey.
		$db->query(q{
			delete from osm_reconstruction_jobs
			where user_id = ? and correction_journey_id = ? and id <> ?
				and status in ('done', 'failed')
		}, $uid, $journey_id, $job->{id});
	}
	return $job;
}

sub complete_correction {
	my ($self, $id, $preview, $db) = @_;
	$db //= $self->{pg}->db;
	return 0 + $db->query(q{
		update osm_reconstruction_jobs
		set status = 'done', total = 1, processed = 1, succeeded = 1,
			finished_at = now(), updated_at = now(), message = null,
			correction_preview = ?::jsonb
		where id = ? and correction_journey_id is not null and status = 'running'
	}, JSON::PP->new->encode($preview), $id)->rows;
}

sub discard_correction {
	my ($self, $db, $uid, $journey_id, $job_id) = @_;
	$db->query(q{
		delete from osm_reconstruction_jobs
		where user_id = ? and correction_journey_id = ? and id = ?
			and status in ('done', 'failed')
	}, $uid, $journey_id, $job_id);
}

# Obtain source and ID from the underlying row, not the public journey view.
# The same lock order (journey before job) is used for enqueue and adoption.
sub correction_track {
	my ($self, $db, $uid, $journey_id, $lock) = @_;
	$db //= $self->{pg}->db;
	return $db->query(q{
		select j.polyline_id, p.source, p.source_metadata
		from journeys j join polylines p on p.id = j.polyline_id
		where j.id = ? and j.user_id = ? and not j.cancelled
			and j.train_id = 'manual' and p.source = 'osm'
			and p.polyline <> '[]'::jsonb
	} . ($lock ? ' for update of j' : ''), $journey_id, $uid)->expand->hash;
}

# Every processor (including the one-shot command) uses this guard. A
# session lock must be explicitly released before Mojo::Pg pools the DB
# handle. If acquisition or release fails, discard the connection.
sub with_worker_lock {
	my ($self, $callback) = @_;
	my $db = $self->{pg}->db;
	my $locked;
	my $acquired = eval {
		$locked = $db->query('select pg_try_advisory_lock(782211) as locked')->hash->{locked};
		1;
	};
	if (!$acquired) {
		my $error = $@ || 'Could not acquire OSM worker lock';
		eval { $db->dbh->disconnect };
		die $error;
	}
	return 0 unless $locked;

	my $ok = eval { $callback->($db); 1 };
	my $error = $@;
	my $released = eval {
		die 'OSM worker lock lost' unless
			$db->query('select pg_advisory_unlock(782211) as unlocked')->hash->{unlocked};
		1;
	};
	if (!$released) {
		my $release_error = $@ || 'Could not release OSM worker lock';
		eval { $db->dbh->disconnect };
		die $release_error;
	}
	die($error || 'OSM worker failed') unless $ok;
	return 1;
}

sub claim_next {
	my ($self, $db) = @_;
	$db //= $self->{pg}->db;
	my $tx = $db->begin;
	my $job = $db->query(
		q{
			select id, user_id, correction_journey_id, correction_request, nightly_date
			from osm_reconstruction_jobs
			where status = 'queued' order by id limit 1
			for update skip locked
		}
	)->expand->hash;
	if ($job) {
		$db->query(
			q{
				update osm_reconstruction_jobs
				set status = 'running', started_at = now(),
					updated_at = now(), message = null
				where id = ?
			}, $job->{id}
		);
	}
	$tx->commit;
	return $job;
}

# Only the worker holding the session advisory lock may call this.
sub recover_interrupted {
	my ( $self, $lock_db ) = @_;
	$lock_db->query(
		q{
			update osm_reconstruction_jobs
			set status = 'queued', started_at = null, updated_at = now(),
				finished_at = null, message = null, correction_preview = null,
				failure_details = '[]'::jsonb,
				total = case when correction_journey_id is null then 0 else 1 end,
				processed = 0, succeeded = 0, skipped = 0, failed = 0
			where status = 'running'
		}
	);
}

sub journey_candidates {
	my ($self, $uid, $db, $nightly, $graph) = @_;
	$db //= $self->{pg}->db;
	$graph //= graph_generation();
	# Cached distance is a cheap hint. Recheck a suspicious existing track
	# only on an explicit calculation, never overwrite it.
	return $db->query(q{
		select j.id, j.train_type, j.train_line,
			case when p.polyline is not null and p.polyline <> '[]'::jsonb then 1 else 0 end as has_track,
			case when p.polyline is not null and p.polyline <> '[]'::jsonb
				and coalesce(j.distance_polyline,0) <= 0 then 1 else 0 end as check_track,
			} . ROUTE_KEY . q{ as route_key
		from journeys j left join polylines p on p.id = j.polyline_id
		where j.user_id = ? and not j.cancelled
			and (not ?::boolean or not exists (
				select 1 from osm_reconstruction_retry r
				where r.journey_id = j.id and r.graph_key = ?
					and r.route_key = } . ROUTE_KEY . q{ and r.retry_after > now()
					and (p.polyline is null or p.polyline = '[]'::jsonb)
			))
		order by j.id
	}, $uid, $nightly ? 1 : 0, $graph)->hashes->to_array;
}

# Set a finite retry delay only if the failed request still belongs to the
# unchanged journey and has no track. Manual jobs ignore this delay.
sub remember_failure {
	my ($self, $db, $uid, $id, $route_key, $graph) = @_;
	return unless defined $route_key;
	return $db->query(q{
		insert into osm_reconstruction_retry (journey_id, route_key, graph_key, retry_after)
		select j.id, ?, ?, now() + interval '7 days'
		from journeys j left join polylines p on p.id = j.polyline_id
		where j.id = ? and j.user_id = ? and not j.cancelled
			and (p.polyline is null or p.polyline = '[]'::jsonb)
			and } . ROUTE_KEY . q{ = ?
		on conflict (journey_id) do update set route_key = excluded.route_key,
			graph_key = excluded.graph_key, retry_after = excluded.retry_after
	}, $route_key, $graph, $id, $uid, $route_key)->rows;
}

sub clear_retry {
	my ($self, $db, $uid, $id) = @_;
	return $db->query(q{delete from osm_reconstruction_retry r using journeys j
		where j.id = r.journey_id and j.user_id = ? and j.id = ?}, $uid, $id)->rows;
}

sub update_progress {
	my ( $self, $id, $counts, $db, $failure ) = @_;
	$db //= $self->{pg}->db;
	my $details = JSON::PP->new->encode($failure ? [$failure] : []);
	return 0 + $db->query(
		q{
			update osm_reconstruction_jobs
			set total = ?, processed = ?, succeeded = ?, skipped = ?,
				failed = ?, updated_at = now(),
				failure_details = case when jsonb_array_length(failure_details) < ?
					then failure_details || ?::jsonb else failure_details end
			where id = ? and status = 'running'
		}, @{$counts}{qw(total processed succeeded skipped failed)},
		MAX_FAILURE_DETAILS, $details, $id
	)->rows;
}

sub complete {
	my ( $self, $id, $counts, $db ) = @_;
	$db //= $self->{pg}->db;
	return 0 + $db->query(
		q{
			update osm_reconstruction_jobs
			set status = 'done', total = ?, processed = ?, succeeded = ?,
				skipped = ?, failed = ?, finished_at = now(),
				updated_at = now(), message = null
			where id = ? and status = 'running'
		}, @{$counts}{qw(total processed succeeded skipped failed)}, $id
	)->rows;
}

sub fail {
	my ( $self, $id, $error, $db ) = @_;
	$db //= $self->{pg}->db;
	return 0 + $db->query(
		q{
			update osm_reconstruction_jobs
			set status = 'failed', message = ?, finished_at = now(),
				updated_at = now()
			where id = ? and status = 'running'
		}, $error, $id
	)->rows;
}

1;
