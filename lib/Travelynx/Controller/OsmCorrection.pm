package Travelynx::Controller::OsmCorrection;

# SPDX-License-Identifier: AGPL-3.0-or-later
use Mojo::Base 'Mojolicious::Controller';
use Mojo::JSON qw(encode_json);
use List::Util qw(min max);
use Travelynx::Helper::OSMConfig qw(rail_db_path);
use Travelynx::Helper::OSMRoute qw(routing_profile reconstruction_request correction_snapshot
  correction_plan job_corrections route_signature saved_corrections valid_segment ridden_coordinates);

sub _id {
	my ($self) = @_;
	my $id = $self->stash('id');
	return ($id // '') =~ /\A[1-9][0-9]{0,9}\z/ && $id <= 2147483647 ? $id : undef;
}

sub _context {
	my ($self, $uid, $id, $db, $lock) = @_;
	my $track = $self->osm_jobs->correction_track($db, $uid, $id, $lock);
	return if not $track;
	my $journey = $self->journeys->get_single(db => $db, uid => $uid,
		journey_id => $id, with_polyline => 1);
	return if not $journey;
	my ($start, $end) = $self->journeys->get_route_indexes($journey);
	my $coords = ridden_coordinates($journey, $start, $end, ($track->{source_metadata} // {})->{route_scope});
	return if not $coords;
	return {
		journey => $journey, start => $start, end => $end, coords => $coords,
		snapshot => correction_snapshot($journey, $track, $start, $end),
		constraints => saved_corrections($journey, $track, $start, $end),
	};
}

sub show {
	my ($self) = @_;
	my $uid = $self->current_user->{id};
	my $id = $self->_id;
	return $self->reply->not_found if not $id;
	my $db = $self->app->pg->db;
	my $ctx = $self->_context($uid, $id, $db, 0);
	return $self->reply->not_found if not $ctx;
	my $job = $self->osm_jobs->latest_correction($uid, $id, $db);
	my $active = $job && $job->{status} =~ /\A(?:queued|running)\z/;
	my $stale = $job && $job->{correction_request}{snapshot} ne $ctx->{snapshot};
	my $form_constraints = $job && !$stale ? job_corrections($job->{correction_request}) : $ctx->{constraints};
	my $form_segment = $job && !$stale ? $job->{correction_request}{segment}
	  : (sort { $a <=> $b } keys %{$ctx->{constraints}})[0] // $ctx->{start};
	my $new_coords;
	if ($job && !$stale && $job->{status} eq 'done' && $job->{correction_preview}) {
		$new_coords = ridden_coordinates({
			%{$ctx->{journey}}, polyline => $job->{correction_preview}{polyline},
		}, $ctx->{start}, $ctx->{end}, ($job->{correction_preview}{source_metadata} // {})->{route_scope});
	}
	my @groups = ({
		polylines => encode_json([$ctx->{coords}]), color => '#673ab7', opacity => 0.8,
	});
	my @points = @{$ctx->{coords}};
	if ($new_coords) {
		push @groups, { polylines => encode_json([$new_coords]), color => '#00897b', opacity => 0.85 };
		push @points, @$new_coords;
	}
	return $self->render(
		template => 'osm_correction', title => 'travelynx: Route korrigieren',
		ctx => $ctx, job => $job, active => $active, stale => $stale,
		has_preview => !!$new_coords, form_constraints => $form_constraints, form_segment => $form_segment, with_map => 1, with_autocomplete => !$active,
		with_osm_correction_form => !$active,
		backend_id => $ctx->{journey}{backend_id},
		polyline_groups => \@groups, station_coordinates => [],
		bounds => [[min(map { $_->[0] } @points), min(map { $_->[1] } @points)],
			[max(map { $_->[0] } @points), max(map { $_->[1] } @points)]],
	);
}

sub change {
	my ($self) = @_;
	if ($self->validation->csrf_protect->has_error('csrf_token')) {
		return $self->render('bad_request', csrf => 1, status => 400);
	}
	my $uid = $self->current_user->{id};
	my $id = $self->_id;
	return $self->reply->not_found if not $id;
	my $action = $self->param('action') // '';
	my $db = $self->app->pg->db;
	my $tx = $db->begin;
	my $ctx = $self->_context($uid, $id, $db, 1);
	return $self->reply->not_found if not $ctx;
	my $journey = $ctx->{journey};
	my $message;
	my $applied = 0;
	if ($action eq 'calculate') {
		# Normal station lookup, in the journey's original backend.
		my @names = grep { length } map { s/^\s+|\s+$//gr } @{$self->every_param('via')};
		my $segment = $self->param('segment');
		my @vias;
		if (not -r rail_db_path()) {
			$message = 'Lokale OSM-Bahnnetzdaten sind nicht lesbar.';
		}
		elsif (not valid_segment($journey->{route}, $ctx->{start}, $ctx->{end}, $segment)) {
			$message = 'Bitte einen gültigen Streckenabschnitt auswählen.';
		}
		elsif (not @names and not exists $ctx->{constraints}{$segment}) {
			$message = 'Bitte mindestens eine Zwischenstation angeben.';
		}
		elsif (grep { length($_) > 160 } @names) {
			$message = 'Ein Stationsname ist zu lang.';
		}
		else {
			for my $name (@names) {
				my $s = ($name =~ /\A[0-9]+\z/ && (length($name) > 10 or $name > 2147483647))
				  ? undef : $self->stations->search($name, db => $db,
					backend_id => $journey->{backend_id});
				if (not $s or not defined $s->{lat} or not defined $s->{lon}) {
					$message = "Unbekannte Zwischenstation: $name";
					last;
				}
				push @vias, [$s->{name}, $s->{eva}, {lat => $s->{lat}, lon => $s->{lon}}];
			}
		}
		if (not $message) {
			my %constraints = %{$ctx->{constraints}};
			if (@vias) {
				$constraints{$segment} = \@vias;
			}
			else {
				delete $constraints{$segment};
			}
			my ($expanded, $via_indices) = correction_plan($journey->{route}, $ctx->{start}, $ctx->{end},
				\%constraints);
			if (not $expanded) {
				$message = 'Bitte einen gültigen Streckenabschnitt auswählen.';
			}
			else {
				my $profile = routing_profile($journey->{type}, $journey->{line});
				my ($request, $reason) = defined $profile
				  ? reconstruction_request($expanded, $profile, $ctx->{start}, $ctx->{end} + @$via_indices) : (undef, 'Kein Schienenverkehr');
				if (not $request) {
					$message = $reason;
				}
				else {
					my $job = $self->osm_jobs->enqueue_correction($db, $uid, $id, {
						snapshot => $ctx->{snapshot}, segment => 0 + $segment, vias => \@vias,
						constraints => \%constraints,
					});
					$message = $job ? 'Die Routenvorschau wird berechnet.'
					  : 'Eine Routenberechnung läuft bereits. Bitte warte auf deren Abschluss.';
				}
			}
		}
	}
	elsif ($action eq 'apply' or $action eq 'discard') {
		my $job = $self->osm_jobs->latest_correction($uid, $id, $db, 1);
		my $job_id = $self->param('job_id') // '';
		if (not $job or $job->{id} ne $job_id or $job->{status} !~ /\A(?:done|failed)\z/) {
			$message = 'Diese Vorschau ist nicht mehr verfügbar.';
		}
		elsif ($action eq 'discard') {
			$self->osm_jobs->discard_correction($db, $uid, $id, $job->{id});
			$message = 'Vorschau verworfen. Die bisherige Route bleibt erhalten.';
		}
		elsif ($job->{status} ne 'done' or not $job->{correction_preview}
			or $job->{correction_request}{snapshot} ne $ctx->{snapshot}) {
			$message = 'Die Fahrt wurde geändert oder es liegt keine gültige Vorschau vor.';
		}
		else {
			my $preview = $job->{correction_preview};
			my $constraints = job_corrections($job->{correction_request});
			my ($expanded) = correction_plan($journey->{route}, $ctx->{start}, $ctx->{end}, $constraints);
			my $signature = route_signature($journey, $ctx->{start}, $ctx->{end});
			if (not $expanded or not defined $signature or not ridden_coordinates({%$journey, polyline => $preview->{polyline}},
					$ctx->{start}, $ctx->{end}, ($preview->{source_metadata} // {})->{route_scope})) {
				$message = 'Die neue Route ist ungültig. Die bisherige Route bleibt erhalten.';
			}
			else {
				$self->journeys->set_polyline(
					db => $db, uid => $uid, journey_id => $id,
					edited => ($journey->{edited} // 0) | 0x0040,
					polyline => $preview->{polyline},
					from_eva => $journey->{from_eva}, to_eva => $journey->{to_eva},
					stats_ts => $journey->{rt_dep_ts}, source => 'osm',
					source_metadata => {
						%{$preview->{source_metadata} // {}},
						correction => {version => 1, route_signature => $signature, constraints => $constraints},
					},
				);
				$self->osm_jobs->discard_correction($db, $uid, $id, $job->{id});
				$message = 'Die korrigierte Route wurde übernommen.';
				$applied = 1;
			}
		}
	}
	else {
		return $self->render('bad_request', message => 'Ungültige Aktion', status => 400);
	}
	$tx->commit;
	$self->flash(osm_correction_message => $message);
	return $applied ? $self->redirect_to("/journey/$id")
	  : $self->redirect_to('osm_correction', id => $id);
}

1;
