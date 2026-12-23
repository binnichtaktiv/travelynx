package Travelynx::Command::osmroutes;

# SPDX-License-Identifier: AGPL-3.0-or-later
use Mojo::Base 'Mojolicious::Command';

use Travelynx::Helper::OSMProcess;
use JSON::PP ();
use Travelynx::Helper::OSMConfig qw(rail_db_path parallelism graph_generation);
use Travelynx::Helper::MapGeometry qw(track_state);
use Travelynx::Helper::OSMRoute qw(routing_profile reconstruction_request ride_result_polyline
  correction_snapshot correction_plan correction_plan_polyline job_corrections ridden_coordinates);
use Mojo::JSON qw(decode_json encode_json);
use Travelynx::Helper::OSMFailure qw(journey_failure);

has description => 'Process one queued OSM route reconstruction job';
has usage       => sub { shift->extract_usage };

sub run {
	my ($self, $check_nightly) = @_;

	my $jobs = $self->app->osm_jobs;
	return $jobs->with_worker_lock(sub {
		my ($db) = @_;
		# No other processor can be running while we hold the lock. Retry
		# abandoned work, including a failed attempt to record an error.
		$jobs->recover_interrupted($db);
		if ($check_nightly && -r rail_db_path()) {
			my $ok = eval {
				my $queued = $jobs->enqueue_nightly($db);
				$self->app->log->info("OSM nightly reconstruction: $queued jobs queued") if $queued;
				1;
			};
			$self->app->log->error("OSM nightly scheduling failed: $@") unless $ok;
		}
		my $job = $jobs->claim_next($db);
		return unless $job;

		my $ok = eval {
			$self->_process_job($job, $db);
			1;
		};
		if (!$ok) {
			my $error = $@ || 'Unbekannter Fehler bei der OSM-Rekonstruktion';
			$error =~ s/\s+/ /g;
			$error = substr($error, 0, 1000);
			$self->app->log->error("OSM reconstruction job $job->{id} failed: $error");
			$jobs->fail($job->{id}, $error, $db);
		}
	});
}

sub _process_job {
	my ( $self, $job, $db ) = @_;

	my $app     = $self->app;
	my $jobs    = $app->osm_jobs;
	my $uid     = $job->{user_id};
	my $job_id  = $job->{id};
	my $db_path = rail_db_path();
	my $router  = $app->home->child('scripts', 'osm-rail-router.py')->to_string;

	die 'TRAVELYNX_OSM_RAIL_DB fehlt oder ist nicht lesbar'
	  if not $db_path or not -r $db_path;
	die "OSM-Router nicht lesbar: $router" if not -r $router;

	if ($job->{correction_journey_id}) {
		return $self->_process_correction($job, $router, $db_path, $db);
	}

	my $graph = graph_generation($db_path);
	my $rows = $jobs->journey_candidates($uid, $db, $job->{nightly_date}, $graph);
	# An automatic check should not report an error every night for known
	# non-rail modes if the same account has both trains and bus journeys.
	if ($job->{nightly_date}) {
		$rows = [grep { defined routing_profile($_->{train_type}, $_->{train_line}) } @$rows];
	}
	my @pending = grep { !$_->{has_track} || (!$job->{nightly_date} && $_->{check_track}) } @$rows;
	my $skipped = @$rows - @pending;
	my $counts = {
		total => scalar @$rows, processed => $skipped,
		skipped => $skipped, succeeded => 0, failed => 0,
	};
	return unless $jobs->update_progress($job_id, $counts, $db);

	my $parallel = parallelism();
	$app->log->info("OSM reconstruction job $job_id: $parallel parallel routers");
	while (@pending) {
		my @batch;
		for my $journey (splice @pending, 0, $parallel) {
			my $entry = { id => $journey->{id}, route_key => $journey->{route_key} };
			push @batch, $entry;
			my $ok = eval {
				my ($fresh) = $app->journeys->get(db => $db, uid => $uid,
					journey_id => $journey->{id}, with_polyline => 1);
				if (!$fresh) {
					$entry->{skip} = 1;
				} elsif (defined $fresh->{polyline} && (ref $fresh->{polyline} ne 'ARRAY' || @{$fresh->{polyline}})) {
					my ($start, $end) = $app->journeys->get_route_indexes($fresh);
					if (track_state($fresh, $start, $end) eq 'usable') {
						$entry->{skip} = 1;
					} else {
						$entry->{reason} = 'Vorhandene Strecke passt nicht zur Fahrt';
						$entry->{existing_track} = 1;
					}
				} else {
					$entry->{journey} = $fresh;
					($entry->{task}, $entry->{reason}) = $self->_start_reconstruction($fresh, $router, $db_path);
				}
				1;
			};
			$entry->{reason} = $@ || 'Preparation failed' if not $ok;
		}
		# Only the parent accesses PostgreSQL. All children are external routers.
		for my $entry (@batch) {
			my $failure;
			my $ok = eval {
				if ($entry->{skip}) {
					$counts->{skipped}++;
				}
				else {
					my ($success, $reason) = (0, $entry->{reason});
					if ($entry->{task}) {
						($success, $reason) = $self->_finish_reconstruction($entry->{journey}, $entry->{task}, $uid, $db);
					}
					if ($success) {
						$counts->{succeeded}++;
						if (defined $entry->{route_key}) {
							eval { $jobs->clear_retry($db, $uid, $entry->{id}); 1 }
								or $app->log->error("OSM retry cleanup: $@");
						}
					}
					else {
						$app->log->debug("OSM journey $entry->{id}: " . ($reason // 'unknown error'));
						$failure = journey_failure($entry->{id}, $reason, ($entry->{journey} // {})->{route});
						$counts->{failed}++;
						if (defined $entry->{route_key} && !$entry->{existing_track}
							&& ($reason // '') =~ /\A(?:Keine plausible Bahnverbindung|Mindestens ein Halt|OSM-Router Zeitlimit|Start\/Ziel nicht|Fahrt enthält weniger)/) {
							# Retry bookkeeping must not turn a counted failure into a second one.
							eval { $jobs->remember_failure($db, $uid, $entry->{id}, $entry->{route_key}, $graph); 1 }
								or $app->log->error("OSM retry state: $@");
						}
					}
				}
				1;
			};
			if ( not $ok ) {
				$counts->{failed}++;
				$app->log->error("OSM journey $entry->{id}: $@");
				$failure = journey_failure($entry->{id}, undef);
			}
			$counts->{processed}++;
			return unless $jobs->update_progress($job_id, $counts, $db, $failure);
		}
	}

	return unless $jobs->complete($job_id, $counts, $db);

	$app->log->info(
		"OSM reconstruction job $job_id completed: "
		  . "$counts->{succeeded} reconstructed, $counts->{skipped} skipped, $counts->{failed} failed"
	);
}

# A correction only prepares a draft. The HTTP adoption action is the sole
# place that may replace an existing OSM track.
sub _process_correction {
	my ($self, $job, $router, $db_path, $db) = @_;
	my $app = $self->app;
	my $uid = $job->{user_id};
	my $jid = $job->{correction_journey_id};
	my $request = $job->{correction_request};
	my $track = $app->osm_jobs->correction_track($db, $uid, $jid);
	my $journey = $app->journeys->get_single(db => $db, uid => $uid, journey_id => $jid,
		with_polyline => 1);
	die "Fahrt wurde geändert oder gelöscht\n" if not $track or not $journey;
	my ($start, $end) = $app->journeys->get_route_indexes($journey);
	die "Fahrt wurde zwischenzeitlich geändert\n"
	  if not ridden_coordinates($journey, $start, $end, ($track->{source_metadata} // {})->{route_scope})
	  or correction_snapshot($journey, $track, $start, $end) ne $request->{snapshot};

	my ($expanded, $via_indices) = correction_plan($journey->{route}, $start, $end,
		job_corrections($request));
	die "Ungültige Zwischenstationen\n" if not $expanded;
	my $profile = routing_profile($journey->{type}, $journey->{line});
	die "Kein Schienenverkehr\n" if not defined $profile;
	my ($input, $reason) = reconstruction_request($expanded, $profile, $start, $end + @$via_indices);
	die "$reason\n" if not $input;
	$app->log->info("OSM correction job $job->{id}: journey $jid");
	my $task = Travelynx::Helper::OSMProcess->start(encode_json($input),
		'python3', $router, 'route', $db_path);
	my ($json, $error) = $task->finish;
	if (defined $error) {
		$app->log->warn("OSM correction router: $error");
		die($error =~ /^timeout:/ ? "OSM-Router Zeitlimit erreicht\n" : "OSM-Router Prozessfehler\n");
	}
	my $result = eval { decode_json($json) };
	my ($polyline, $failure) = correction_plan_polyline($result, $expanded, $via_indices, $start, $end + @$via_indices);
	die "$failure\n" if not $polyline;
	# Expanded scope includes routing-only waypoints. Persist original
	# journey indices so later correction and reuse can validate it.
	$result->{source_metadata}{route_scope} = [$start, $end] if $result->{route_scope};
	die "Ungültiger Streckenabschnitt\n" if not ridden_coordinates(
		{ %$journey, polyline => $polyline }, $start, $end,
		($result->{source_metadata} // {})->{route_scope});
	return unless $app->osm_jobs->complete_correction($job->{id}, {
		polyline => $polyline,
		source_metadata => $result->{source_metadata},
	}, $db);
	$app->log->info("OSM correction job $job->{id}: preview ready");
}

sub _start_reconstruction {
	my ( $self, $journey, $router, $db_path ) = @_;

	my $profile = routing_profile($journey->{type}, $journey->{line});
	return ( 0, 'Kein Schienenverkehr' ) if not defined $profile;
	my @route = @{ $journey->{route} // [] };
	return ( 0, 'Fahrt enthält weniger als zwei Halte' ) if @route < 2;
	my ( $start, $end ) = $self->app->journeys->get_route_indexes($journey);
	return ( 0, 'Start/Ziel nicht in Route gefunden' )
	  if $start < 0 or $end <= $start;
	my ( $request, $reason ) = reconstruction_request(\@route, $profile, $start, $end);
	return ( 0, $reason ) if not $request;
	return (Travelynx::Helper::OSMProcess->start(encode_json($request),
		'python3', $router, 'route', $db_path), undef);
}

sub _finish_reconstruction {
	my ($self, $journey, $task, $uid, $db) = @_;
	my @route = @{ $journey->{route} };
	my ($start, $end) = $self->app->journeys->get_route_indexes($journey);
	my ($json, $error) = $task->finish;
	if (defined $error) {
		$self->app->log->warn("OSM router: $error");
		return (0, $error =~ /^timeout: ([0-9]+)s/
			? "OSM-Router Zeitlimit erreicht: ${1}s" : 'OSM-Router Prozessfehler');
	}

	my $result = eval { decode_json($json) };
	my ( $polyline, $reason ) = ride_result_polyline($result, \@route, $start, $end);
	return ( 0, $reason ) if not $polyline;

	# Lock and recheck after routing: a user may have uploaded or edited a track.
	my $tx = $db->begin;
	my $locked = $db->query('select id from journeys where id = ? and user_id = ? and not cancelled for update', $journey->{id}, $uid)->hash;
	return ( 0, 'Fahrt wurde gelöscht' ) if not $locked;
	my $fresh = $self->app->journeys->get_single(db => $db, uid => $uid, journey_id => $journey->{id}, with_polyline => 1);
	return ( 0, 'Fahrt wurde zwischenzeitlich geändert' )
	  if not $fresh or $fresh->{cancelled} or @{ $fresh->{polyline} // [] }
	  or JSON::PP->new->canonical->encode($fresh->{route}) ne JSON::PP->new->canonical->encode(\@route)
	  or $fresh->{from_eva} != $journey->{from_eva} or $fresh->{to_eva} != $journey->{to_eva}
	  or (routing_profile($fresh->{type}, $fresh->{line}) // '') ne (routing_profile($journey->{type}, $journey->{line}) // '');
	my ($fresh_start, $fresh_end) = $self->app->journeys->get_route_indexes($fresh);
	return (0, 'Fahrt wurde zwischenzeitlich geändert')
	  if $fresh_start != $start or $fresh_end != $end;
	$self->app->journeys->set_polyline(
		db => $db,
		uid        => $uid,
		journey_id => $journey->{id},
		edited     => ( $fresh->{edited} // 0 ) | 0x0040,
		polyline   => $polyline,
		from_eva   => $journey->{from_eva},
		to_eva     => $journey->{to_eva},
		stats_ts   => $fresh->{rt_dep_ts},
		source     => 'osm',
		source_metadata => $result->{source_metadata},
	);

	$tx->commit;
	return ( 1, undef );
}

1;
