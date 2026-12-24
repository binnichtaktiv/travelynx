package Travelynx::Controller::Traveling;

# Copyright (C) 2020-2023 Birte Kristina Friesel
# Copyright (C) 2025 networkException <git@nwex.de>
#
# SPDX-License-Identifier: AGPL-3.0-or-later
use Mojo::Base 'Mojolicious::Controller';
use utf8;

use DateTime;
use DateTime::Format::Strptime;
use GIS::Distance;
use List::Util      qw(uniq min max);
use List::UtilsBy   qw(max_by uniq_by);
use Mojo::UserAgent;
use Mojo::Promise;
use Mojo::JSON qw(encode_json decode_json);
use Text::CSV;
use Travel::Status::DE::IRIS::Stations;
use JSON::PP ();
use Scalar::Util qw(blessed);
use Travelynx::Helper::BackendError qw(backend_error_status);
use Travelynx::Helper::GPXImport qw(parse_gpx match_gpx_stops resolve_gpx_scope);
use Travelynx::Helper::Navigation qw(journey_add_source);
use Travelynx::Helper::OSMConfig qw(rail_db_path);
use Travelynx::Helper::GPXExport qw(prepare_gpx prepare_daily_gpx);
use Travelynx::Helper::MapGeometry qw(track_state);
use Travelynx::Helper::JourneyDetails qw(journey_share_text);
use Travelynx::Helper::HistoryView qw(history_matches_query);

# Internal Helpers

sub has_str_in_list {
	my ( $str, @strs ) = @_;
	if ( List::Util::any { $str eq $_ } @strs ) {
		return 1;
	}
	return;
}

sub compute_effective_visibility {
	my ( $self, $default_visibility, $journey_visibility ) = @_;
	if ( $journey_visibility eq 'default' ) {
		return $default_visibility;
	}
	return $journey_visibility;
}

# Station lookup failures must always finish the HTTP request, including
# synchronous backend exceptions and missing/unexpected error objects.
sub _render_backend_failure {
	my ($self, $error) = @_;
	my $status = backend_error_status($error);
	if ($status == 404) {
		return $self->render('not_found', status => 404, message => 'Bahnhof nicht gefunden.');
	}
	$self->app->log->warn("Station backend request failed (HTTP $status)");
	return $self->render(
		$status == 504 ? 'gateway_timeout' : 'bad_gateway',
		message => ($status == 504 ? 'Zeitlimit beim Fahrplandienst erreicht.'
		    : 'Fahrplandienst derzeit nicht verfügbar.'),
		status => $status, select_new_backend => 1,
	);
}

sub _lookup_backend_station {
	my ($self, $station, $kind, $service) = @_;
	$self->render_later;
	Mojo::Promise->resolve->then(sub {
		if ($kind eq 'dbris') {
			return $self->dbris->get_station_id_p($station);
		}
		return $self->motis->get_station_by_query_p(service => $service, query => $station);
	})->then(sub {
		my ($result) = @_;
		my $id = $kind eq 'dbris' ? $result->{id} : $result->id;
		die 'Missing station ID' unless defined $id && length $id;
		my $url = $self->url_for('/s/' . $id);
		$url->query($kind => $service) if defined $service && length $service;
		return $self->redirect_to($url);
	})->catch(sub {
		return $self->_render_backend_failure($_[0]);
	})->wait;
	return;
}

# Controllers

sub homepage {
	my ($self) = @_;
	if ( $self->is_user_authenticated ) {
		my $user     = $self->current_user;
		my $uid      = $user->{id};
		my $status   = $self->get_user_status;
		my @timeline = $self->in_transit->get_timeline(
			uid   => $uid,
			short => 1
		);
		$self->stash( timeline => [@timeline] );
		my @recent_targets;
		if ( $status->{checked_in} ) {
			my $map_data = {};
			if ( $status->{arr_name} ) {
				$map_data = $self->journeys_to_map_data(
					journeys         => [$status],
					show_full_route  => 1,
					with_now_markers => 1,
				);
			}
			my $journey_visibility
			  = $self->compute_effective_visibility(
				$user->{default_visibility_str},
				$status->{visibility_str} );
			$self->render(
				'landingpage',
				user               => $user,
				user_status        => $status,
				journey_visibility => $journey_visibility,
				with_map           => 1,
				%{$map_data},
			);
			$self->users->mark_seen( uid => $uid );
			return;
		}
		else {
			@recent_targets = uniq_by { $_->{external_id_or_eva} }
			$self->journeys->get_latest_checkout_stations( uid => $uid );
		}
		$self->render(
			'landingpage',
			user              => $user,
			user_status       => $status,
			recent_targets    => \@recent_targets,
			with_autocomplete => 1,
			with_geolocation  => 1,
			backend_id        => $user->{backend_id},
		);
		$self->users->mark_seen( uid => $uid );
	}
	else {
		$self->render( 'landingpage', intro => 1 );
	}
}

sub status_card {
	my ($self) = @_;
	my $user   = $self->current_user;
	my $status = $self->get_user_status;
	my $uid    = $user->{id};

	delete $self->stash->{layout};

	my @timeline = $self->in_transit->get_timeline(
		uid   => $uid,
		short => 1
	);
	$self->stash( timeline => [@timeline] );

	if ( $status->{checked_in} ) {
		my $map_data = {};
		if ( $status->{arr_name} ) {
			$map_data = $self->journeys_to_map_data(
				journeys         => [$status],
				show_full_route  => 1,
				with_now_markers => 1,
			);
		}
		my $journey_visibility
		  = $self->compute_effective_visibility(
			$user->{default_visibility_str},
			$status->{visibility_str} );
		$self->render(
			'_checked_in',
			journey            => $status,
			journey_visibility => $journey_visibility,
			%{$map_data},
		);
	}
	elsif ( $status->{cancellation} ) {
		$self->render( '_cancelled_departure',
			journey => $status->{cancellation} );
	}
	else {
		$self->render( '_checked_out', journey => $status );
	}
}

sub geolocation {
	my ($self) = @_;

	my $lon        = $self->param('lon');
	my $lat        = $self->param('lat');
	my $backend_id = $self->param('backend') // 0;

	if (
		not(    defined $lon
			and defined $lat
			and $lon =~ m{^ -? \d+ [.e]? \d* $}x
			and $lat =~ m{^ -? \d+ [.e]? \d* $}x )
	  )
	{
		$self->render(
			json => { error => "Invalid lon/lat (${lon}/${lat}) received" } );
		return;
	}

	if ( $backend_id !~ m{ ^ \d+ $ }x ) {
		$self->render(
			json => { error => "Invalid backend (${backend_id}) received" } );
		return;
	}

	my ( $dbris_service, $efa_service, $hafas_service, $motis_service );
	my $backend = $self->stations->get_backend( backend_id => $backend_id );
	if ( $backend->{dbris} ) {
		$dbris_service = $backend->{name};
	}
	if ( $backend->{efa} ) {
		$efa_service = $backend->{name};
	}
	elsif ( $backend->{hafas} ) {
		$hafas_service = $backend->{name};
	}
	elsif ( $backend->{motis} ) {
		$motis_service = $backend->{name};
	}

	if ($dbris_service) {
		$self->render_later;

		$self->dbris->geosearch_p(
			latitude  => $lat,
			longitude => $lon
		)->then(
			sub {
				my ($dbris)  = @_;
				my $distance = GIS::Distance->new;
				my @results  = map {
					{
						name     => $_->name,
						eva      => $_->eva,
						distance => $distance->distance_metal(
							$lat, $lon, $_->lat, $_->lon
						),
						dbris => $dbris_service,
					}
				} uniq_by { $_->name } $dbris->results;
				if ( @results > 10 ) {
					@results = @results[ 0 .. 9 ];
				}
				$self->render(
					json => {
						candidates => [@results],
					}
				);
			}
		)->catch(
			sub {
				my ($err) = @_;
				$self->render(
					json => {
						candidates => [],
						error      => $err,
					},

					# The frontend JavaScript does not have an XHR error handler yet
					# (and if it did, I do not know whether it would have access to our JSON body).
					# So, for now, we do the bad thing™ and return HTTP 200 even though the request to the backend was not successful.
					# status => 502,
				);
			}
		)->wait;
		return;
	}
	elsif ($efa_service) {
		$self->render_later;

		Travel::Status::DE::EFA->new_p(
			promise    => 'Mojo::Promise',
			user_agent => Mojo::UserAgent->new,
			service    => $efa_service,
			coord      => {
				lat => $lat,
				lon => $lon
			}
		)->then(
			sub {
				my ($efa) = @_;
				my @results = map {
					{
						name     => $_->full_name,
						eva      => $_->id_code,
						distance => $_->distance_m / 1e3,
						efa      => $efa_service,
					}
				} $efa->results;
				if ( @results > 10 ) {
					@results = @results[ 0 .. 9 ];
				}
				$self->render(
					json => {
						candidates => [@results],
					}
				);
			}
		)->catch(
			sub {
				my ($err) = @_;
				$self->render(
					json => {
						candidates => [],
						error      => $err,
					},

					# See above
					# status => 502
				);
			}
		)->wait;
		return;
	}
	elsif ($hafas_service) {
		$self->render_later;

		my $agent = $self->ua;
		if ( my $proxy = $self->app->config->{hafas}{$hafas_service}{proxy} ) {
			$agent = Mojo::UserAgent->new;
			$agent->proxy->http($proxy);
			$agent->proxy->https($proxy);
		}

		Travel::Status::DE::HAFAS->new_p(
			promise    => 'Mojo::Promise',
			user_agent => $agent,
			service    => $hafas_service,
			geoSearch  => {
				lat => $lat,
				lon => $lon
			}
		)->then(
			sub {
				my ($hafas) = @_;
				my @hafas = map {
					{
						name     => $_->name,
						eva      => $_->eva,
						distance => $_->distance_m / 1000,
						hafas    => $hafas_service
					}
				} $hafas->results;
				if ( @hafas > 10 ) {
					@hafas = @hafas[ 0 .. 9 ];
				}
				$self->render(
					json => {
						candidates => [@hafas],
					}
				);
			}
		)->catch(
			sub {
				my ($err) = @_;
				$self->render(
					json => {
						candidates => [],
						error      => $err,
					},

					# See above
					#status => 502
				);
			}
		)->wait;

		return;
	}
	elsif ($motis_service) {
		$self->render_later;

		Travel::Status::MOTIS->new_p(
			promise    => 'Mojo::Promise',
			user_agent => $self->ua,
			time_zone  => 'Europe/Berlin',

			service             => $motis_service,
			stops_by_coordinate => {
				lat => $lat,
				lon => $lon
			}
		)->then(
			sub {
				my ($motis) = @_;
				my @motis = map {
					{
						id       => $_->id,
						name     => $_->name,
						distance => 0,
						motis    => $motis_service,
					}
				} $motis->results;

				if ( @motis > 10 ) {
					@motis = @motis[ 0 .. 9 ];
				}

				$self->render(
					json => {
						candidates => [@motis],
					}
				);
			}
		)->catch(
			sub {
				my ($err) = @_;
				$self->render(
					json => {
						candidates => [],
						error      => $err,
					},

					# See above
					#status => 502
				);
			}
		)->wait;

		return;
	}

	my @iris = map {
		{
			ds100    => $_->[0][0],
			name     => $_->[0][1],
			eva      => $_->[0][2],
			lon      => $_->[0][3],
			lat      => $_->[0][4],
			distance => $_->[1],
			hafas    => 0,
		}
	} Travel::Status::DE::IRIS::Stations::get_station_by_location( $lon,
		$lat, 10 );
	@iris = uniq_by { $_->{name} } @iris;
	if ( @iris > 5 ) {
		@iris = @iris[ 0 .. 4 ];
	}
	$self->render(
		json => {
			candidates => [@iris],
		}
	);

}

sub travel_action {
	my ($self) = @_;
	my $params = $self->req->json;

	if ( ref $params ne 'HASH' or not exists $params->{action} ) {
		$params = $self->req->params->to_hash;
	}

	if ( not $self->is_user_authenticated ) {

		# We deliberately do not set the HTTP status for these replies, as it
		# confuses jquery.
		$self->render(
			json => {
				success => 0,
				error   => 'Session error, please login again',
			},
		);
		return;
	}

	# Keep the existing JSON response contract used by the browser's
	# check-in, checkout, undo and delete actions.
	if ($self->validation->input($params)->csrf_protect->has_error('csrf_token')) {
		return $self->render(json => {
			success => 0,
			error => 'Sicherheitscheck fehlgeschlagen. Bitte die Seite neu laden.',
		});
	}

	if ( not $params->{action} ) {
		$self->render(
			json => {
				success => 0,
				error   => 'Missing action value',
			},
		);
		return;
	}

	my $station = $params->{station};

	if ( $params->{action} eq 'checkin' ) {

		my $status = $self->get_user_status;
		my $promise;

		if (    $status->{checked_in}
			and $status->{arr_eva}
			and $status->{arrival_countdown} <= 0 )
		{
			$promise = $self->checkout_p( station => $status->{arr_eva} );
		}
		else {
			$promise = Mojo::Promise->resolve;
		}

		$self->render_later;
		$promise->then(
			sub {
				return $self->checkin_p(
					dbris        => $params->{dbris},
					efa          => $params->{efa},
					hafas        => $params->{hafas},
					motis        => $params->{motis},
					station      => $params->{station},
					train_id     => $params->{train},
					train_suffix => $params->{suffix},
					ts           => $params->{ts},
				);
			}
		)->then(
			sub {
				my $destination = $params->{dest};
				if ( not $destination ) {
					$self->render(
						json => {
							success     => 1,
							redirect_to => '/',
						},
					);
					return;
				}

				# Silently ignore errors -- if they are permanent, the user will see
				# them when selecting the destination manually.
				return $self->checkout_p(
					station => $destination,
					force   => 0
				);
			}
		)->then(
			sub {
				my ( $still_checked_in, undef ) = @_;
				if ( my $destination = $params->{dest} ) {
					my $station_link = '/s/' . $destination;
					if ( $status->{is_dbris} ) {
						$station_link .= '?dbris=' . $status->{backend_name};
					}
					elsif ( $status->{is_efa} ) {
						$station_link .= '?efa=' . $status->{backend_name};
					}
					elsif ( $status->{is_hafas} ) {
						$station_link .= '?hafas=' . $status->{backend_name};
					}
					$self->render(
						json => {
							success     => 1,
							redirect_to => $still_checked_in
							? '/'
							: $station_link,
						},
					);
				}
				return;
			}
		)->catch(
			sub {
				my ($error) = @_;
				$self->render(
					json => {
						success => 0,
						error   => $error,
					},
				);
			}
		)->wait;
	}
	elsif ( $params->{action} eq 'checkout' ) {
		$self->render_later;
		my $status = $self->get_user_status;
		$self->checkout_p(
			station => $params->{station},
			force   => $params->{force}
		)->then(
			sub {
				my ( $still_checked_in, $error ) = @_;
				my $station_link = '/s/' . $params->{station};
				if ( $status->{is_dbris} ) {
					$station_link .= '?dbris=' . $status->{backend_name};
				}
				elsif ( $status->{is_efa} ) {
					$station_link .= '?efa=' . $status->{backend_name};
				}
				elsif ( $status->{is_hafas} ) {
					$station_link .= '?hafas=' . $status->{backend_name};
				}

				if ($error) {
					$self->render(
						json => {
							success => 0,
							error   => $error,
						},
					);
				}
				else {
					$self->render(
						json => {
							success     => 1,
							redirect_to => $still_checked_in
							? '/'
							: $station_link,
						},
					);
				}
				return;
			}
		)->catch(
			sub {
				my ($error) = @_;
				$self->render(
					json => {
						success => 0,
						error   => $error,
					},
				);
				return;
			}
		)->wait;
	}
	elsif ( $params->{action} eq 'undo' ) {
		my $status = $self->get_user_status;
		my $error  = $self->undo( $params->{undo_id} );
		if ($error) {
			$self->render(
				json => {
					success => 0,
					error   => $error,
				},
			);
		}
		else {
			my $redir = '/';
			if ( $status->{checked_in} or $status->{cancelled} ) {
				if ( $status->{is_dbris} ) {
					$redir
					  = '/s/'
					  . $status->{dep_eva}
					  . '?dbris='
					  . $status->{backend_name};
				}
				elsif ( $status->{is_efa} ) {
					$redir
					  = '/s/'
					  . $status->{dep_eva} . '?efa='
					  . $status->{backend_name};
				}
				elsif ( $status->{is_hafas} ) {
					$redir
					  = '/s/'
					  . $status->{dep_eva}
					  . '?hafas='
					  . $status->{backend_name};
				}
				elsif ( $status->{is_motis} ) {
					$redir
					  = '/s/'
					  . $status->{dep_external_id}
					  . '?motis='
					  . $status->{backend_name};
				}
				else {
					$redir = '/s/' . $status->{dep_ds100};
				}
			}
			$self->render(
				json => {
					success     => 1,
					redirect_to => $redir,
				},
			);
		}
	}
	elsif ( $params->{action} eq 'cancelled_from' ) {
		$self->render_later;
		$self->checkin_p(
			dbris    => $params->{dbris},
			efa      => $params->{efa},
			hafas    => $params->{hafas},
			motis    => $params->{motis},
			station  => $params->{station},
			train_id => $params->{train},
			ts       => $params->{ts},
		)->then(
			sub {
				$self->render(
					json => {
						success     => 1,
						redirect_to => '/',
					},
				);
			}
		)->catch(
			sub {
				my ($error) = @_;
				$self->render(
					json => {
						success => 0,
						error   => $error,
					},
				);
			}
		)->wait;
	}
	elsif ( $params->{action} eq 'cancelled_to' ) {
		$self->render_later;
		$self->checkout_p(
			station => $params->{station},
			force   => 1
		)->then(
			sub {
				my ( undef, $error ) = @_;
				if ($error) {
					$self->render(
						json => {
							success => 0,
							error   => $error,
						},
					);
				}
				else {
					$self->render(
						json => {
							success     => 1,
							redirect_to => '/',
						},
					);
				}
				return;
			}
		)->catch(
			sub {
				my ($error) = @_;
				$self->render(
					json => {
						success => 0,
						error   => $error,
					},
				);
				return;
			}
		)->wait;
	}
	elsif ( $params->{action} eq 'delete' ) {
		my $error = $self->journeys->delete(
			uid      => $self->current_user->{id},
			id       => $params->{id},
			checkin  => $params->{checkin},
			checkout => $params->{checkout}
		);
		if ($error) {
			$self->render(
				json => {
					success => 0,
					error   => $error,
				},
			);
		}
		else {
			$self->render(
				json => {
					success     => 1,
					redirect_to => '/history',
				},
			);
		}
	}
	else {
		$self->render(
			json => {
				success => 0,
				error   => 'invalid action value',
			},
		);
	}
}

sub station {
	my ($self)    = @_;
	my $station   = $self->stash('station');
	my $train     = $self->param('train');
	my $trip_id   = $self->param('trip_id');
	my $timestamp = $self->param('timestamp');
	my $user      = $self->current_user;
	my $uid       = $user->{id};

	my @timeline = $self->in_transit->get_timeline(
		uid   => $uid,
		short => 1
	);
	my %checkin_by_train;
	for my $checkin (@timeline) {
		push( @{ $checkin_by_train{ $checkin->{train_id} } }, $checkin );
	}
	$self->stash( checkin_by_train => \%checkin_by_train );

	$self->render_later;

	if ( $timestamp and $timestamp =~ m{ ^ \d+ $ }x ) {
		$timestamp = DateTime->from_epoch(
			epoch     => $timestamp,
			time_zone => 'Europe/Berlin'
		);
	}
	else {
		$timestamp = DateTime->now( time_zone => 'Europe/Berlin' );
	}

	my ( $dbris_service, $efa_service, $hafas_service, $motis_service );

	if ( $self->param('dbris') ) {
		$dbris_service = $self->param('dbris');
	}
	elsif ( $self->param('efa') ) {
		$efa_service = $self->param('efa');
	}
	elsif ( $self->param('hafas') ) {
		$hafas_service = $self->param('hafas');
	}
	elsif ( $self->param('motis') ) {
		$motis_service = $self->param('motis');
	}
	else {
		if ( $user->{backend_dbris} ) {
			$dbris_service = $user->{backend_name};
		}
		elsif ( $user->{backend_efa} ) {
			$efa_service = $user->{backend_name};
		}
		elsif ( $user->{backend_hafas} ) {
			$hafas_service = $user->{backend_name};
		}
		elsif ( $user->{backend_motis} ) {
			$motis_service = $user->{backend_name};
		}
	}

	my @suggestions;
	my $use_history         = $self->users->use_history( uid => $uid );
	my $suggestions_enabled = $use_history & 0x01;

	if ($dbris_service && $station !~ m{ [@] L = \d+ }x) {
		return $self->_lookup_backend_station($station, 'dbris', $dbris_service);
	}
	if ($motis_service && $station !~ /_/) {
		return $self->_lookup_backend_station($station, 'motis', $motis_service);
	}

	my $promise = Mojo::Promise->resolve->then(sub {
		if ($dbris_service) {
			return $self->dbris->get_departures_p(
				station => $station, timestamp => $timestamp, lookbehind => 30,
			);
		}
		if ($efa_service) {
			return $self->efa->get_departures_p(
				service => $efa_service, name => $station, timestamp => $timestamp,
				lookbehind => 10, lookahead => 50,
			);
		}
		if ($hafas_service) {
			return $self->hafas->get_departures_p(
				service => $hafas_service, eva => $station, timestamp => $timestamp,
				lookbehind => 30, lookahead => 30,
			);
		}
		if ($motis_service) {
			return $self->motis->get_departures_p(
				service => $motis_service, station_id => $station, timestamp => $timestamp,
				lookbehind => 30, lookahead => 30,
			);
		}
		return $self->iris->get_departures_p(
			station => $station, lookbehind => 120, lookahead => 40, with_related => 1,
		);
	});
	$promise->then(
		sub {
			my ($status) = @_;
			if (!$dbris_service && !$efa_service && !$hafas_service && !$motis_service
				&& (ref($status) ne 'HASH' || $status->{errstr}
				    || ref($status->{results}) ne 'ARRAY')) {
				return Mojo::Promise->reject(
					(ref($status) eq 'HASH' ? $status->{errstr} : undef) || 'Invalid IRIS response');
			}
			my @results;

			my $now = $self->now->epoch;
			my $now_within_range
			  = abs( $timestamp->epoch - $now ) < 1800 ? 1 : 0;

			if ($dbris_service) {

				@results = map { $_->[0] }
				  sort { $b->[1] <=> $a->[1] }
				  map { [ $_, $_->dep->epoch ] } $status->results;

				if ($suggestions_enabled) {
					my ($eva) = ( $station =~ m{ [@] L = (\d+) }x );
					my $backend_id
					  = $self->stations->get_backend_id(
						dbris => $dbris_service );

					my @destinations = $self->journeys->get_connection_targets(
						uid        => $uid,
						backend_id => $backend_id,
						eva        => $eva
					);

					@suggestions = $self->dbris->grep_suggestions(
						status       => $status,
						destinations => \@destinations
					);

					@suggestions
					  = sort { $a->[0]{sort_ts} <=> $b->[0]{sort_ts} }
					  grep { $_->[0]{sort_ts} >= $now - 300 } @suggestions;
				}

				$status = {
					station_eva      => $station,
					related_stations => [],
				};

				if ( $station =~ m{ [@] O = (?<name> [^@]+ ) [@] }x ) {
					$status->{station_name} = $+{name};
				}
			}
			elsif ($hafas_service) {

				@results = map { $_->[0] }
				  sort { $b->[1] <=> $a->[1] }
				  map { [ $_, $_->datetime->epoch ] } $status->results;
				if ( $status->station->{eva} ) {
					$self->stations->add_meta(
						eva   => $status->station->{eva},
						meta  => $status->station->{evas} // [],
						hafas => $hafas_service,
					);
				}
				$status = {
					station_eva  => $status->station->{eva},
					station_name => (
						List::Util::reduce { length($a) < length($b) ? $a : $b }
						@{ $status->station->{names} }
					),
					related_stations => [],
				};
			}
			elsif ($efa_service) {
				@results = map { $_->[0] }
				  sort { $b->[1] <=> $a->[1] }
				  map  { [ $_, $_->datetime->epoch ] }
				  grep { $_->datetime } $status->results;

				if ($suggestions_enabled) {
					my $backend_id
					  = $self->stations->get_backend_id( efa => $efa_service );

					my @destinations = $self->journeys->get_connection_targets(
						uid        => $uid,
						backend_id => $backend_id,
						eva        => $status->stop->id_num,
					);

					@suggestions = $self->efa->grep_suggestions(
						status       => $status,
						destinations => \@destinations
					);

					@suggestions
					  = sort { $a->[0]{sort_ts} <=> $b->[0]{sort_ts} }
					  grep {
						      $_->[0]{sort_ts} >= $now - 300
						  and $_->[0]{sort_ts} <= $now + 1800
					  } @suggestions;
				}

				$status = {
					station_eva      => $status->stop->id_num,
					station_name     => $status->stop->full_name,
					related_stations => [],
				};
			}
			elsif ($motis_service) {
				@results = map { $_->[0] }
				  sort { $b->[1] <=> $a->[1] }
				  map  { [ $_, $_->stopover->departure->epoch ] }
				  $status->results;

				$status = {
					station_eva  => $station,
					station_name => $status->{result}->name,
					related_stations => [],
				};
			}
			else {

				# You can't check into a train which terminates here
				@results = grep { $_->departure } @{ $status->{results} };

				@results = map { $_->[0] }
				  sort { $b->[1] <=> $a->[1] }
				  map {
					[ $_, $_->departure->epoch // $_->sched_departure->epoch ]
				  } @results;

				if ($suggestions_enabled) {
					my @destinations = $self->journeys->get_connection_targets(
						uid        => $uid,
						backend_id => 0,
						eva        => $status->{station_eva},
					);
					@suggestions = $self->iris->grep_suggestions(
						results      => \@results,
						destinations => \@destinations
					);
					@suggestions
					  = sort { $a->[0]{sort_ts} <=> $b->[0]{sort_ts} }
					  grep {
						      $_->[0]{sort_ts} >= $now - 300
						  and $_->[0]{sort_ts} <= $now + 1800
					  } @suggestions;
				}
			}

			my $user_status = $self->get_user_status;

			my $can_check_out = 0;
			my ($eva) = ( $station =~ m{ [@] L = (\d+) }x );
			$eva //= $status->{station_eva};
			if ( $user_status->{checked_in} ) {
				for my $stop ( @{ $user_status->{route_after} } ) {
					if (
						$stop->[1] eq $eva
						or List::Util::any { $stop->[1] eq $_->{uic} }
						@{ $status->{related_stations} }
					  )
					{
						$can_check_out = 1;
						last;
					}
				}
			}

			if ( $trip_id and ( $dbris_service or $hafas_service ) ) {
				@results = grep { $_->id eq $trip_id } @results;
			}
			elsif ( $train and not $hafas_service ) {
				@results
				  = grep { $_->type . ' ' . $_->train_no eq $train } @results;
			}

			$self->render(
				'departures',
				user             => $user,
				dbris            => $dbris_service,
				efa              => $efa_service,
				hafas            => $hafas_service,
				motis            => $motis_service,
				eva              => $status->{station_eva},
				datetime         => $timestamp,
				now_in_range     => $now_within_range,
				results          => \@results,
				station          => $status->{station_name},
				related_stations => $status->{related_stations},
				user_status      => $user_status,
				can_check_out    => $can_check_out,
				suggestions      => \@suggestions,
				title            => "travelynx: $status->{station_name}",
			);
		}
	)->catch(
		sub {
			my ($err, $status) = @_;
			if (ref($status) eq 'HASH' && ref($status->{suggestions}) eq 'ARRAY'
				&& @{$status->{suggestions}}) {
				return $self->render('disambiguation', suggestions => $status->{suggestions}, status => 300);
			}
			if ($efa_service && blessed($status) && $status->can('name_candidates')) {
				my @suggestions = eval { map { { name => $_->name, eva => $_->id_num } }
					$status->name_candidates };
				if (@suggestions) {
					return $self->render('disambiguation', suggestions => \@suggestions, status => 300);
				}
			}
			if ($hafas_service && blessed($status) && $status->can('errcode')
				&& ((eval { $status->errcode }) // '') eq 'LOCATION') {
				return Mojo::Promise->resolve->then(sub {
					return $self->hafas->search_location_p(service => $hafas_service, query => $station);
				})->then(sub {
					my ($hafas2) = @_;
					my @suggestions = $hafas2->results;
					if (@suggestions == 1) {
						return $self->redirect_to($self->url_for('/s/' . $suggestions[0]->eva)
							->query(hafas => $hafas_service));
					}
					if (!@suggestions) {
						return $self->_render_backend_failure('unknown station');
					}
					return $self->render('disambiguation',
						suggestions => [map { {name => $_->name, eva => $_->eva} } @suggestions],
						status => 300);
				})->catch(sub {
					return $self->_render_backend_failure($_[0]);
				});
			}
			return $self->_render_backend_failure($err);
		}
	)->wait;
	$self->users->mark_seen( uid => $uid );
}

sub redirect_to_station {
	my ($self) = @_;
	my $station = $self->param('station');

	if ($self->param('backend_dbris')) {
		return $self->_lookup_backend_station($station, 'dbris', ($self->current_user // {})->{backend_name});
	}
	if ($self->param('backend_motis')) {
		return $self->_lookup_backend_station($station, 'motis', $self->param('backend_motis'));
	}
	return $self->redirect_to("/s/${station}");
}

sub cancelled {
	my ($self) = @_;
	my @journeys = $self->journeys->get(
		uid                 => $self->current_user->{id},
		cancelled           => 1,
		with_datetime       => 1,
		with_route_datetime => 1
	);

	$self->respond_to(
		json => { json => [@journeys] },
		any  => {
			template => 'cancelled',
			journeys => [@journeys]
		}
	);
}

sub reconstruct_missing_polylines {
	my ($self) = @_;
	if ( $self->validation->csrf_protect->has_error('csrf_token') ) {
		return $self->render('bad_request', csrf => 1, status => 400);
	}

	my $uid = $self->current_user->{id};
	if ( not -r rail_db_path() ) {
		$self->flash(
			osm_message =>
			  'Lokale OSM-Bahnnetzdaten sind nicht konfiguriert oder nicht lesbar.'
		);
		return $self->redirect_to('/history');
	}

	my $job;
	my $ok = eval {
		$job = $self->osm_jobs->enqueue($uid);
		1;
	};
	if ( not $ok ) {
		$self->app->log->error(
			'Could not enqueue OSM reconstruction job: ' . ($@ || 'unknown error')
		);
		$self->flash( osm_message =>
			  'Der OSM-Rekonstruktionsauftrag konnte nicht angelegt werden. Details stehen im Serverprotokoll.' );
	}
	elsif ( not $job ) {
		$self->flash( osm_message => 'Eine Routenberechnung läuft bereits.' );
	}
	else {
		$self->flash( osm_started => $job->{id} );
	}
	return $self->redirect_to('/history');
}

sub history {
	my ($self) = @_;
	my $osm_job = $self->osm_jobs->latest( $self->current_user->{id} );

	$self->render(
		template => 'history',
		title    => $self->L('ui.title.history'),
		osm_job  => $osm_job,
		with_osm_job_status => 1,
		history_dashboard   => 1,
	);
}

# Same authenticated, escaped template as the history page. No full-page
# rendering or writes while polling.
sub osm_job_status {
	my ($self) = @_;
	my $job = $self->osm_jobs->latest($self->current_user->{id});
	$self->res->headers->cache_control('private, no-store');
	my $html = $self->render_to_string(template => '_osm_job_result',
		format => 'html', layout => undef, osm_job => $job);
	return $self->render(json => {
		status => $job ? $job->{status} : 'none',
		html => "$html",
	});
}

sub commute {
	my ($self) = @_;

	my $year        = $self->param('year');
	my $filter_type = $self->param('filter_type') || 'exact';
	my $station     = $self->param('station');

	# DateTime is very slow when looking far into the future due to DST changes
	# -> Limit time range to avoid accidental DoS.
	if (
		not(    $year
			and $year =~ m{ ^ [0-9]{4} $ }x
			and $year > 1990
			and $year < 2100 )
	  )
	{
		$year = DateTime->now( time_zone => 'Europe/Berlin' )->year - 1;
	}
	my $interval_start = DateTime->new(
		time_zone => 'Europe/Berlin',
		year      => $year,
		month     => 1,
		day       => 1,
		hour      => 0,
		minute    => 0,
		second    => 0,
	);
	my $interval_end = $interval_start->clone->add( years => 1 );

	my @journeys = $self->journeys->get(
		uid           => $self->current_user->{id},
		after         => $interval_start,
		until         => $interval_end,
		with_datetime => 1,
	);

	if ( not $station ) {
		my %candidate_count;
		for my $journey (@journeys) {
			my $dep = $journey->{rt_departure};
			my $arr = $journey->{rt_arrival};
			if ( $arr->dow <= 5 and $arr->hour <= 12 ) {
				$candidate_count{ $journey->{to_name} }++;
			}
			elsif ( $dep->dow <= 5 and $dep->hour > 12 ) {
				$candidate_count{ $journey->{from_name} }++;
			}
			else {
				# Avoid selecting an intermediate station for multi-leg commutes.
				# Assumption: The intermediate station is also used for private
				# travels -> penalize stations which are used on weekends or at
				# unexpected times.
				$candidate_count{ $journey->{from_name} }--;
				$candidate_count{ $journey->{to_name} }--;
			}
		}
		$station = max_by { $candidate_count{$_} } keys %candidate_count;
	}

	my %journeys_by_month;
	my %count_by_month;
	my $total = 0;

	my $prev_doy = 0;
	for my $journey ( reverse @journeys ) {
		my $month = $journey->{rt_departure}->month;
		if (
			(
				$filter_type eq 'exact' and ( $journey->{to_name} eq $station
					or $journey->{from_name} eq $station )
			)
			or (
				$filter_type eq 'substring'
				and (  $journey->{to_name} =~ m{\Q$station\E}
					or $journey->{from_name} =~ m{\Q$station\E} )
			)
			or (
				$filter_type eq 'regex'
				and (  $journey->{to_name} =~ m{$station}
					or $journey->{from_name} =~ m{$station} )
			)
		  )
		{
			push( @{ $journeys_by_month{$month} }, $journey );

			my $doy = $journey->{rt_departure}->day_of_year;
			if ( $doy != $prev_doy ) {
				$count_by_month{$month}++;
				$total++;
			}

			$prev_doy = $doy;
		}
	}

	$self->param( year        => $year );
	$self->param( filter_type => $filter_type );
	$self->param( station     => $station );

	$self->render(
		template          => 'commute',
		with_autocomplete => 1,
		journeys_by_month => \%journeys_by_month,
		count_by_month    => \%count_by_month,
		total_journeys    => $total,
		title             => $self->L('ui.title.commute'),
		months            => [
			map { $self->L('ui.month.' . $_) } 1 .. 12
		],
	);
}

sub map_history {
	my ($self) = @_;

	if ( not $self->param('route_type') ) {
		$self->param( route_type => 'polyline' );
	}

	my $route_type    = $self->param('route_type');
	my $filter_from   = $self->param('filter_from');
	my $filter_until  = $self->param('filter_to');
	my $filter_type   = $self->param('filter_type');
	my $with_polyline = $route_type eq 'beeline' ? 0 : 1;

	my $parser = DateTime::Format::Strptime->new(
		pattern   => '%F',
		locale    => 'de_DE',
		time_zone => 'Europe/Berlin'
	);

	# A malformed date must not become an unbounded history query or a 500.
	for my $date ($filter_from, $filter_until) {
		if (defined $date and length $date) {
			my $parsed = $date =~ /\A\d{4}-\d{2}-\d{2}\z/
			  && substr($date, 0, 4) < 2100
			  && eval { $parser->parse_datetime($date) };
			return $self->render('bad_request', message => 'Ungültiges Datum', status => 400)
			  unless $parsed;
			$date = $parsed;
		}
		else {
			$date = undef;
		}
	}
	if ($filter_from && $filter_until && $filter_from > $filter_until) {
		return $self->render('bad_request', message => 'Ungültiger Zeitraum', status => 400);
	}

	my $year;
	if (    $filter_from
		and $filter_from->day == 1
		and $filter_from->month == 1
		and $filter_until
		and $filter_until->day == 31
		and $filter_until->month == 12
		and $filter_from->year == $filter_until->year )
	{
		$year = $filter_from->year;
	}

	my @journeys = $self->journeys->get(
		uid           => $self->current_user->{id},
		with_polyline => $with_polyline,
		after         => $filter_from,
		until         => $filter_until ? $filter_until->clone->add(days => 1) : undef,
	);

	if ($filter_type) {
		my @filter = split( qr{, *}, $filter_type );
		@journeys
		  = grep { has_str_in_list( $_->{type}, @filter ) } @journeys;
	}

	if ( not @journeys ) {
		$self->render(
			template            => 'history_map',
			with_map            => 1,
			skipped_journeys    => [],
			station_coordinates => [],
			polyline_groups     => [],
		);
		return;
	}

	my $include_manual = $self->param('include_manual') ? 1 : 0;

	my $res = $self->journeys_to_map_data(
		journeys       => \@journeys,
		route_type     => $route_type,
		include_manual => $include_manual
	);

	$self->render(
		template => 'history_map',
		year     => $year,
		with_map => 1,
		title    => $self->L('ui.title.map'),
		%{$res}
	);
}

sub sorted_history {
	my ($self) = @_;

	my $sort_by = $self->param('sort_by') // 'delay-arr';
	$sort_by = 'delay-arr'
		unless $sort_by =~ /\A(?:delay-arr|delay-dep|sched-duration|rt-duration)\z/;
	my $sort_order = ($self->param('sort_order') // '') eq 'asc' ? 'asc' : 'desc';
	$self->param(sort_by => $sort_by);
	$self->param(sort_order => $sort_order);
	my $key = $sort_by =~ tr{-}{_}r;

	my @journeys = $self->journeys->get_ranked(
		uid     => $self->current_user->{id},
		sort    => $sort_order,
		sort_by => $key,
	);

	$self->render(
		template => 'sorted_history',
		journeys => \@journeys,
		sort_key => $key,
	);
}

sub json_history {
	my ($self) = @_;
	$self->res->headers->cache_control('private, no-store');

	$self->render(
		json => [
			$self->journeys->get(
				uid           => $self->current_user->{id},
				with_polyline => 1,
				verbose       => 1
			)
		]
	);
}

sub csv_history {
	my ($self) = @_;
	$self->res->headers->cache_control('private, no-store');

	my $csv = Text::CSV->new( { eol => "\r\n" } );
	my $buf = q{};

	$csv->combine(
		qw(type line number),
		'departure stop name',
		'departure stop id',
		'arrival stop name',
		'arrival stop id',
		'scheduled departure',
		'real-time departure',
		'scheduled arrival',
		'real-time arrival',
		'operator',
		'operators',
		'carriage type',
		'comment',
		'id'
	);
	$buf .= $csv->string;

	for my $journey (
		$self->journeys->get(
			uid           => $self->current_user->{id},
			with_datetime => 1
		)
	  )
	{
		if (
			$csv->combine(
				$journey->{type},
				$journey->{line},
				$journey->{no},
				$journey->{from_name},
				$journey->{from_eva},
				$journey->{to_name},
				$journey->{to_eva},
				$journey->{sched_departure}->strftime('%Y-%m-%d %H:%M:%S'),
				$journey->{rt_departure}->strftime('%Y-%m-%d %H:%M:%S'),
				$journey->{sched_arrival}->strftime('%Y-%m-%d %H:%M:%S'),
				$journey->{rt_arrival}->strftime('%Y-%m-%d %H:%M:%S'),
				$journey->{user_data}{operator} // q{},
				join( q{ | }, @{ $journey->{user_data}{operators} // [] } ),
				join( q{ + },
					map { $_->{desc} // $_->{name} }
					  @{ $journey->{user_data}{wagongroups} // [] } ),
				$journey->{user_data}{comment} // q{},
				$journey->{id}
			)
		  )
		{
			$buf .= $csv->string;
		}
	}

	$self->render(
		text   => $buf,
		format => 'csv'
	);
}

sub year_in_review {
	my ($self) = @_;
	my $year = $self->stash('year');

	# DateTime is very slow when looking far into the future due to DST changes
	# -> Limit time range to avoid accidental DoS.
	if ( not( $year =~ m{ ^ [0-9]{4} $ }x and $year > 1990 and $year < 2100 ) )
	{
		$self->render( 'not_found', status => 404 );
		return;
	}

	my $now = $self->now;
	if (
		not( $year < $now->year or ( $now->month == 12 and $now->day == 31 ) ) )
	{
		$self->render(
			'not_found',
			message =>
'Der aktuelle Jahresrückblick wird erst zum Jahresende (am 31.12.) freigeschaltet',
			status => 404
		);
		return;
	}

	my ( $stats, $review ) = $self->journeys->get_stats(
		uid    => $self->current_user->{id},
		year   => $year,
		review => 1
	);

	if (!$stats->{num_trains}) {
		return $self->render('not_found',
			message => 'Keine Fahrten im angefragten Jahr gefunden.', status => 404);
	}

	$self->render(
		'year_in_review',
		title  => ($self->L('ui.title.review') . " $year"),
		year   => $year,
		stats  => $stats,
		review => $review,
		months => [$self->journeys->get_months_for_year(uid => $self->current_user->{id}, year => $year)],
	);

}

sub yearly_history {
	my ($self) = @_;
	$self->respond_to(
		json => sub { $self->_yearly_history(1) },
		any  => sub { $self->_yearly_history(0) },
	);
}

sub _yearly_history {
	my ($self, $json) = @_;
	my $year   = $self->stash('year');
	my $filter = $self->param('filter');
	my @journeys;

	# DateTime is very slow when looking far into the future due to DST changes
	# -> Limit time range to avoid accidental DoS.
	if ( not( $year =~ m{ ^ [0-9]{4} $ }x and $year > 1990 and $year < 2100 ) )
	{
		$self->render( 'not_found', format => 'html', status => 404 );
		return;
	}
	my $interval_start = DateTime->new(
		time_zone => 'Europe/Berlin',
		year      => $year,
		month     => 1,
		day       => 1,
		hour      => 0,
		minute    => 0,
		second    => 0,
	);
	my $interval_end = $interval_start->clone->add( years => 1 );
	my $track_filter = $self->param('track') // 'all';
	$track_filter = 'all' unless $track_filter =~ /\A(?:missing|present|incompatible)\z/;
	@journeys = $self->journeys->get(
		uid           => $self->current_user->{id},
		after         => $interval_start,
		until         => $interval_end,
		sort          => 'asc',
		summary       => $json ? undef : 'history',
		with_datetime => 1,
		with_track_presence => $track_filter ne 'all',
	);

	my $query         = $self->param('q') // q{};
	my $manual_filter = $self->param('manual') // 'all';
	my $quality_filter = $self->param('quality') // 'all';
	my $from_date = $self->param('from_date') // q{};
	my $to_date = $self->param('to_date') // q{};
	my $train_type_filter = lc( $self->param('train_type') // q{} );
	my $completeness = $self->param('completeness') // 'all';
	$query =~ s{^\s+|\s+$}{}g;
	$manual_filter = 'all' unless $manual_filter =~ /\A(?:manual|tracked)\z/;
	$quality_filter = 'all' unless $quality_filter =~ /\A(?:actual|timetable|estimated|unset)\z/;
	$completeness = 'all' unless $completeness =~ /\A(?:complete|incomplete)\z/;
	$from_date = '' unless $from_date =~ /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/;
	$to_date = '' unless $to_date =~ /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/;
	$train_type_filter =~ s{^\s+|\s+$}{}g;

	if ($track_filter ne 'all') {
		@journeys = grep {
			my $state = $_->{has_track} ? 'usable' : 'missing';
			# Distance is cached when the track is attached or edited.
			# Only read geometry for a stored track with no usable distance.
			if ($_->{has_track} && ($_->{distance_polyline} // 0) <= 0) {
				my $full = $self->journeys->get_single(
					uid => $self->current_user->{id}, journey_id => $_->{id},
					with_polyline => 1,
				);
				$state = $full ? track_state($full, $self->journeys->get_route_indexes($full))
					: 'incompatible';
			}
			$state eq ($track_filter eq 'present' ? 'usable' : $track_filter);
		} @journeys;
		delete $_->{has_track} for @journeys;
	}
	if ( $manual_filter =~ m{^(?:manual|tracked)$} ) {
		@journeys = grep {
			$manual_filter eq 'manual' ? $_->{is_manual} : not $_->{is_manual}
		} @journeys;
	}
	if ( $quality_filter =~ m{^(?:actual|timetable|estimated|unset)$} ) {
		@journeys = grep {
			# Data-quality labels describe manually entered historical journeys.
			my $quality = ( $_->{user_data} // {} )->{time_quality} // q{};
			$_->{is_manual}
				and ( $quality_filter eq 'unset' ? not $quality : $quality eq $quality_filter )
		} @journeys;
	}
	if (length $query) {
		@journeys = grep { history_matches_query($_, $query) } @journeys;
	}
	if ( $from_date =~ m{^\d{4}-\d{2}-\d{2}$} ) {
		@journeys = grep { $_->{rt_departure}->ymd ge $from_date } @journeys;
	}
	if ( $to_date =~ m{^\d{4}-\d{2}-\d{2}$} ) {
		@journeys = grep { $_->{rt_departure}->ymd le $to_date } @journeys;
	}
	if (length $train_type_filter) {
		@journeys = grep { lc( $_->{type} // q{} ) eq $train_type_filter } @journeys;
	}
	if ( $completeness eq 'incomplete' ) {
		@journeys = grep {
			not $_->{from_name} or not $_->{to_name}
				or not $_->{sched_departure}->epoch
				or not $_->{sched_arrival}->epoch
		} @journeys;
	}
	elsif ( $completeness eq 'complete' ) {
		@journeys = grep {
			$_->{from_name} and $_->{to_name}
				and $_->{sched_departure}->epoch and $_->{sched_arrival}->epoch
		} @journeys;
	}

	my $single_filter = ($filter // '') eq 'single';
	if ($single_filter) {
		@journeys = $self->journeys->grep_single(@journeys);
	}

	my $filter_active = length($query) || $manual_filter ne 'all'
		|| $track_filter ne 'all' || $quality_filter ne 'all'
		|| length($from_date) || length($to_date)
		|| length($train_type_filter) || $completeness ne 'all' || $single_filter;

	if (!@journeys && !$filter_active) {
		$self->render(
			'not_found',
			format  => 'html',
			status  => 404,
			message => 'Keine Fahrten im angefragten Jahr gefunden.'
		);
		return;
	}

	my $stats = $self->journeys->get_stats(
		uid  => $self->current_user->{id},
		year => $year
	) if $json || !$filter_active;

	my $with_review;
	my $now = $self->now;
	if ( $year < $now->year or ( $now->month == 12 and $now->day == 31 ) ) {
		$with_review = 1;
	}

	my %km_by_day;
	for my $journey (@journeys) {
		my $mmdd = $journey->{rt_departure}->strftime('%m/%d');
		$km_by_day{$mmdd} += ($journey->{distance} // 0) / 1e3;
	}

	if ($json) {
		return $self->render(json => { journeys => [@journeys], statistics => $stats });
	}
	$self->render(
		template    => 'history_by_year',
		title       => "travelynx: $year",
		journeys       => [@journeys],
		km_by_day      => \%km_by_day,
		year           => $year,
		query           => $query,
		manual_filter   => $manual_filter,
		quality_filter   => $quality_filter,
		from_date        => $from_date,
		to_date          => $to_date,
		train_type_filter => $train_type_filter,
		completeness     => $completeness,
		track_filter    => $track_filter,
		single_filter   => $single_filter,
		filter_active   => $filter_active ? 1 : 0,
		have_review => $with_review,
		statistics  => $stats
	);

}

sub monthly_history {
	my ($self) = @_;
	$self->respond_to(
		json => sub { $self->_monthly_history(1) },
		any  => sub { $self->_monthly_history(0) },
	);
}

sub _monthly_history {
	my ($self, $json) = @_;
	my $year   = $self->stash('year');
	my $month  = $self->stash('month');
	my @journeys;
	my @months
	  = (
		map { $self->L('ui.month.' . $_) } 1 .. 12
	  );

	if (
		not(    $year =~ m{ ^ [0-9]{4} $ }x
			and $year > 1990
			and $year < 2100
			and $month =~ m{ ^ [0-9]{1,2} $ }x
			and $month > 0
			and $month < 13 )
	  )
	{
		$self->render( 'not_found', format => 'html', status => 404 );
		return;
	}
	my $interval_start = DateTime->new(
		time_zone => 'Europe/Berlin',
		year      => $year,
		month     => $month,
		day       => 1,
		hour      => 0,
		minute    => 0,
		second    => 0,
	);
	my $interval_end = $interval_start->clone->add( months => 1 );
	@journeys = $self->journeys->get(
		uid           => $self->current_user->{id},
		after         => $interval_start,
		until         => $interval_end,
		sort          => 'asc',
		summary       => $json ? undef : 'history',
		with_datetime => 1
	);

	if ( not @journeys ) {
		$self->render(
			'not_found',
			format  => 'html',
			message => 'Keine Fahrten im angefragten Monat gefunden.',
			status  => 404
		);
		return;
	}

	my $stats = $self->journeys->get_stats(
		uid   => $self->current_user->{id},
		year  => $year,
		month => $month
	);

	my $month_name = $months[ $month - 1 ];

	my %km_by_day;
	for my $journey (@journeys) {
		my $mmdd = $journey->{rt_departure}->strftime('%m/%d');
		$km_by_day{$mmdd} += ($journey->{distance} // 0) / 1e3;
	}

	if ($json) {
		return $self->render(json => { journeys => [@journeys], statistics => $stats });
	}
	$self->render(
		template    => 'history_by_month',
		title       => "travelynx: $month_name $year",
		journeys    => [@journeys],
		km_by_day   => \%km_by_day,
		year        => $year,
		month       => $month,
		month_name  => $month_name,
		filter_from => $interval_start,
		filter_to   => $interval_end->clone->subtract( days => 1 ),
		statistics  => $stats
	);

}

# Calendar day as displayed in the history (local departure, not arrival).
# Use the same half-open range as monthly/yearly history, including DST days.
sub daily_gpx {
	my ($self) = @_;
	$self->res->headers->cache_control('private, no-store');
	my $date = $self->stash('date') // '';
	my ($year, $month, $day) = $date =~ /\A([0-9]{4})-([0-9]{2})-([0-9]{2})\z/;
	my $start;
	if (defined $year && $year > 1990 && $year < 2100) {
		$start = eval {
			DateTime->new(year => $year, month => $month, day => $day,
				time_zone => 'Europe/Berlin');
		};
	}
	return $self->render(text => 'Datum ist nicht korrekt.', format => 'txt', status => 404)
		unless $start;

	my @journeys = $self->journeys->get(
		uid           => $self->current_user->{id},
		after         => $start,
		until         => $start->clone->add(days => 1),
		sort          => 'asc',
		verbose       => 1,
		with_datetime => 1,
		with_polyline => 1,
	);
	return $self->render(text => $self->L('ui.message.gpx-no-journeys'), format => 'txt', status => 404)
		unless @journeys;

	my ($gpx, $error) = prepare_daily_gpx(\@journeys, $start);
	return $self->render(text => $error, format => 'txt', status => 422) unless $gpx;

	my $missing = grep { !$_->{cancelled}
		&& track_state($_, $self->journeys->get_route_indexes($_)) eq 'missing' } @journeys;
	if ($missing && ($self->param('allow_station_only') // '') ne '1') {
		return $self->render(template => 'gpx_station_only', format => 'html',
			title => $self->L('ui.title.gpx'), missing_count => $missing, date => $date, year => $year);
	}

	delete $self->stash->{layout};
	$self->res->headers->content_disposition($gpx->{disposition});
	return $self->render(template => 'polyline', format => 'gpx', tracks => $gpx->{tracks});
}

sub journey_details {
	my ($self) = @_;
	my $journey_id = $self->stash('id');

	my $user = $self->current_user;
	my $uid  = $user->{id};

	$self->param( journey_id => $journey_id );

	if ( not( $journey_id and $journey_id =~ m{ ^ \d+ $ }x ) ) {
		$self->respond_to(
			json => {
				json   => { error => 'not found' },
				status => 404
			},
			any => {
				template => 'journey',
				status   => 404,
				error    => 'notfound',
				journey  => {}
			}
		);
		return;
	}

	my $journey = $self->journeys->get_single(
		uid                 => $uid,
		journey_id          => $journey_id,
		verbose             => 1,
		with_datetime       => 1,
		with_route_datetime => 1,
		with_polyline       => 1,
		with_visibility     => 1,
	);

	if ($journey) {

		if ( $self->stash('polyline_export') ) {
			$self->res->headers->cache_control('private, no-store');
			$self->respond_to(
				gpx => sub {
					my ($gpx, $error) = prepare_gpx($journey);
					return $self->render(text => $error, format => 'txt', status => 422)
						unless $gpx;

					delete $self->stash->{layout};
					$self->res->headers->content_disposition($gpx->{disposition});
					$self->render(template => 'polyline', format => 'gpx',
						tracks => [$gpx]);
				},
				json => sub {
					my $polyline = $journey->{polyline};
					if ( not($polyline and @$polyline) ) {
						$polyline = [map { [$_->[2]{lon}, $_->[2]{lat}, $_->[1]] }
							@{$journey->{route}}];
					}
					$self->render(json => [
						map { $_->[2] ? [$_->[0], $_->[1], int($_->[2])] : $_ } @$polyline
					]);
				},
			);
			return;
		}

		my $map_data = $self->journeys_to_map_data(
			journeys       => [$journey],
			include_manual => 1,
			with_journey_stops => 1,
		);
		my $track_status = track_state($journey, $self->journeys->get_route_indexes($journey));
		my $with_share;
		my $share_text;

		my $visibility
		  = $self->compute_effective_visibility(
			$user->{default_visibility_str},
			$journey->{visibility_str} );

		if (   $visibility eq 'public'
			or $visibility eq 'travelynx'
			or $visibility eq 'followers'
			or $visibility eq 'unlisted' )
		{
			$with_share = 1;
			$share_text = journey_share_text($journey, $self->L('ui.locale.tag') eq 'en-US');
		}

		$self->respond_to(
			json => { json => $journey },
			any  => {
				template => 'journey',
				title    => sprintf(
					$self->L('ui.title.journey'),
					$journey->{type},
					$journey->{line} // '',
					$journey->{no},
					$journey->{sched_departure}->strftime($self->L('ui.format.request'))
				),
				error              => undef,
				journey            => $journey,
				journey_visibility => $visibility,
				with_map           => 1,
				with_share         => $with_share,
				track_status       => $track_status,
				osm_correctable    => ($track_status eq 'usable' and $journey->{is_manual} and
					$self->osm_jobs->correction_track(undef, $uid, $journey_id)) ? 1 : 0,
				share_text         => $share_text,
				%{$map_data},
			}
		);
	}
	else {
		$self->respond_to(
			json => {
				json   => { error => 'not found' },
				status => 404
			},
			any => {
				template => 'journey',
				status   => 404,
				error    => 'notfound',
				journey  => {}
			}
		);
	}

}

sub visibility_form {
	my ($self)     = @_;
	my $dep_ts     = $self->param('dep_ts');
	my $journey_id = $self->param('id');
	my $action     = $self->param('action') // 'none';
	my $user       = $self->current_user;
	my $user_level = $user->{default_visibility_str};
	my $uid        = $user->{id};
	my $status     = $self->get_user_status;
	my $visibility = $status->{visibility_str};
	my $journey;

	if ($journey_id) {
		$journey = $self->journeys->get_single(
			uid             => $uid,
			journey_id      => $journey_id,
			with_datetime   => 1,
			with_visibility => 1,
		);
		$visibility = $journey->{visibility_str};
	}

	if ( $action eq 'save' ) {
		if ( $self->validation->csrf_protect->has_error('csrf_token') ) {
			$self->render(
				'bad_request',
				csrf   => 1,
				status => 400
			);
		}
		elsif ( $dep_ts and $dep_ts != $status->{sched_departure}->epoch ) {
			$self->render(
				'edit_visibility',
				error      => 'old',
				user_level => $user_level,
				journey    => {}
			);
		}
		else {
			if ($dep_ts) {
				$self->in_transit->update_visibility(
					uid        => $uid,
					visibility => $self->param('status_level'),
				);
				$self->redirect_to('/');
				$self->run_hook( $uid, 'update' );
			}
			elsif ($journey_id) {
				$self->journeys->update_visibility(
					uid        => $uid,
					id         => $journey_id,
					visibility => $self->param('status_level'),
				);
				$self->redirect_to( '/journey/' . $journey_id );
			}
		}
		return;
	}

	$self->param( status_level => $visibility );

	if ($journey_id) {
		$self->render(
			'edit_visibility',
			error      => undef,
			user_level => $user_level,
			journey    => $journey
		);
	}
	elsif ( $status->{checked_in} ) {
		$self->param( dep_ts => $status->{sched_departure}->epoch );
		$self->render(
			'edit_visibility',
			error      => undef,
			user_level => $user_level,
			journey    => $status
		);
	}
	else {
		$self->render(
			'edit_visibility',
			error      => 'notfound',
			user_level => $user_level,
			journey    => {}
		);
	}
}

sub comment_form {
	my ($self) = @_;
	my $dep_ts = $self->param('dep_ts');
	my $status = $self->get_user_status;

	if ( not $status->{checked_in} ) {
		$self->render(
			'edit_comment',
			error   => 'notfound',
			journey => {}
		);
	}
	elsif ( not $dep_ts ) {
		$self->param( dep_ts  => $status->{sched_departure}->epoch );
		$self->param( comment => $status->{comment} );
		$self->render(
			'edit_comment',
			error   => undef,
			journey => $status
		);
	}
	elsif ( $self->validation->csrf_protect->has_error('csrf_token') ) {
		$self->render(
			'edit_comment',
			error   => undef,
			journey => $status
		);
	}
	elsif ( $dep_ts != $status->{sched_departure}->epoch ) {

		# TODO find and update appropriate past journey (if it exists)
		$self->param( comment => $status->{comment} );
		$self->render(
			'edit_comment',
			error   => undef,
			journey => $status
		);
	}
	else {
		$self->app->log->debug("set comment");
		my $uid = $self->current_user->{id};
		$self->in_transit->update_user_data(
			uid       => $uid,
			user_data => { comment => $self->param('comment') }
		);
		$self->redirect_to('/');
		$self->run_hook( $uid, 'update' );
	}
}

sub edit_journey {
	my ($self)     = @_;
	my $journey_id = $self->param('journey_id') // '';
	return if ($self->param('action') // '') eq 'save'
	  && !$self->require_form_write;
	my $uid        = $self->current_user->{id};

	if ($journey_id !~ /\A[1-9][0-9]{0,9}\z/ or $journey_id > 2147483647) {
		$self->render(
			'edit_journey',
			status  => 404,
			error   => 'notfound',
			journey => {}
		);
		return;
	}

	my $saving = ($self->param('action') // '') eq 'save';
	my $db = $self->pg->db;
	my $tx = $saving ? $db->begin : undef;
	if ($saving) {
		$db->query('select id from journeys where user_id = ? and id = ? for update',
			$uid, $journey_id);
	}
	my $journey = $self->journeys->get_single(
		db                  => $db,
		uid                 => $uid,
		journey_id          => $journey_id,
		verbose             => 1,
		with_datetime       => 1,
		with_route_datetime => 1,
	);

	if ( not $journey ) {
		$self->render(
			'edit_journey',
			status  => 404,
			error   => 'notfound',
			journey => {}
		);
		return;
	}

	my $error = undef;

	if ($saving) {
		my $parser_sec = DateTime::Format::Strptime->new(
			pattern   => '%d.%m.%Y %H:%M:%S',
			locale    => 'de_DE',
			time_zone => 'Europe/Berlin'
		);
		my $parser_min = DateTime::Format::Strptime->new(
			pattern   => '%d.%m.%Y %H:%M',
			locale    => 'de_DE',
			time_zone => 'Europe/Berlin'
		);

		my %changes;
		for my $key (qw(sched_departure rt_departure sched_arrival rt_arrival)) {
			my $value = $self->param($key);
			next unless defined $value && length $value;
			my $datetime = $parser_sec->parse_datetime($value)
			  // $parser_min->parse_datetime($value);
			if (!$datetime) {
				$error = "Ungültige Zeitangabe: $key";
				last;
			}
			$changes{$key} = $datetime if $datetime->epoch != $journey->{$key}->epoch;
		}
		for my $key (qw(from_name to_name)) {
			$changes{$key} = $self->param($key) if defined $self->param($key)
			  && $self->param($key) ne $journey->{$key};
		}
		if (defined $self->param('time_quality')) {
			my $quality = $self->param('time_quality');
			if (!$journey->{is_manual} || $quality !~ /\A(?:actual|timetable|estimated|)\z/) {
				$error //= 'Ungültige Zeitqualität.';
			}
			elsif ($quality ne (($journey->{user_data} // {})->{time_quality} // '')) {
				$changes{time_quality} = $quality;
			}
		}
		my $comment = $self->param('comment');
		$changes{comment} = $comment if defined $comment
		  && $comment ne (($journey->{user_data} // {})->{comment} // '');
		if (defined $self->param('route')) {
			my @old = map { $_->[0] } @{$journey->{route}};
			my @new = grep { length } map { s/^\s+|\s+$//gr } split /\r?\n/, $self->param('route');
			$changes{route} = \@new if join("\n", @old) ne join("\n", @new);
		}
		my $cancelled = $self->param('cancelled') ? 1 : 0;
		$changes{cancelled} = $cancelled if $cancelled != ($journey->{cancelled} // 0);
		if (!$error && %changes) {
			$error = $self->journeys->update(uid => $uid, db => $db,
				id => $journey->{id}, %changes);
		}

		if ( not $error ) {
			my $updated = $self->journeys->get_single(
				uid                 => $uid,
				db                  => $db,
				journey_id          => $journey_id,
				verbose             => 1,
				with_datetime       => 1,
				with_route_datetime => 1,
			);
			$error = $updated ? $self->journeys->sanity_check($updated) : 'Fahrt nicht gefunden.';
		}
		if ( not $error ) {
			$tx->commit;
			$self->redirect_to("/journey/${journey_id}");
			return;
		}
		undef $tx; # Roll back before rendering the unchanged journey.
		# Keep the submitted values on validation errors. The header still
		# describes the unchanged stored journey, not the rolled-back draft.
	}
	else {
		for my $key (qw(sched_departure rt_departure sched_arrival rt_arrival)) {
			if ( $journey->{$key} and $journey->{$key}->epoch ) {
				if ( $journey->{$key}->second ) {
					$self->param(
						$key => $journey->{$key}->strftime('%d.%m.%Y %H:%M:%S') );
				}
				else {
					$self->param(
						$key => $journey->{$key}->strftime('%d.%m.%Y %H:%M') );
				}
			}
		}

		$self->param(
			route => join( "\n", map { $_->[0] } @{ $journey->{route} } ) );

		$self->param( cancelled => $journey->{cancelled} ? 1 : 0 );
		$self->param( from_name => $journey->{from_name} );
		$self->param( to_name   => $journey->{to_name} );

		$self->param(comment => ($journey->{user_data} // {})->{comment} // '');
		$self->param(time_quality => ($journey->{user_data} // {})->{time_quality} // '');
	}

	$self->render(
		'edit_journey',
		status => $error ? 400 : 200,
		with_autocomplete => 1,
		backend_id        => $journey->{backend_id},
		error             => $error,
		journey           => $journey
	);
}

sub set_polyline {
	my ($self) = @_;
	return unless $self->require_form_write;

	my $journey_id = $self->param('id') // '';
	if ($journey_id !~ /\A[1-9][0-9]{0,9}\z/ or $journey_id > 2147483647) {
		return $self->render('bad_request', message => 'Invalid journey ID', status => 400);
	}
	my $uid = $self->current_user->{id};
	my $db = $self->pg->db;
	my $original = $db->select('journeys', ['polyline_id'],
		{id => $journey_id, user_id => $uid})->hash;
	my $journey = $original && $self->journeys->get_single(
		db => $db, uid => $uid, journey_id => $journey_id);
	if (!$journey) {
		return $self->render('bad_request', message => 'Invalid journey ID', status => 400);
	}

	my $scope = resolve_gpx_scope(
		$self->every_param('upload-scope'),
		defined $self->param('upload-full'),
		defined $self->param('upload-partial'),
	);
	my $upload = $self->req->upload('file');
	if (!$upload || !defined $scope) {
		return $self->render('bad_request', message => 'Bitte wähle eine GPX-Datei und die Art der Strecke.', status => 400);
	}
	if ($upload->asset->size > 10 * 1024 * 1024) {
		return $self->render('bad_request', message => 'GPX-Datei ist größer als 10 MiB.', status => 400);
	}
	my ($points, $error) = parse_gpx($upload->asset->slurp);
	return $self->render('bad_request', message => $error, status => 400) unless $points;

	if (ref $journey->{route} ne 'ARRAY' || @{$journey->{route}} < 2) {
		return $self->render('bad_request', message => 'Die Fahrt hat keine zuordenbare Halteliste.', status => 400);
	}
	my @route = @{$journey->{route}};
	my ($start, $end) = $self->journeys->get_route_indexes($journey);
	if ($start < 0 || $end <= $start || $end > $#route) {
		return $self->render('bad_request', message => 'Gefahrener Streckenabschnitt nicht eindeutig gefunden.', status => 400);
	}
	@route = @route[$start .. $end] if $scope eq 'partial';
	my ($polyline, $reason) = match_gpx_stops($points, \@route);
	return $self->render('bad_request', message => $reason, status => 400) unless $polyline;

	# Matching can be expensive. Lock only for the write, and verify that
	# neither the journey route nor an overlapping upload/correction changed.
	undef $points;
	my $tx = $db->begin;
	my $locked = $db->query('select polyline_id from journeys where id = ? and user_id = ? for update',
		$journey_id, $uid)->hash;
	my $fresh = $locked && $self->journeys->get_single(db => $db, uid => $uid, journey_id => $journey_id);
	my $json = JSON::PP->new->canonical;
	if (!$fresh || ref $fresh->{route} ne 'ARRAY' || ($locked->{polyline_id} // 0) != ($original->{polyline_id} // 0)
		|| $fresh->{from_eva} != $journey->{from_eva} || $fresh->{to_eva} != $journey->{to_eva}
		|| $json->encode($fresh->{route}) ne $json->encode($journey->{route})
		|| join(',', $self->journeys->get_route_indexes($fresh)) ne "$start,$end") {
		return $self->render('bad_request', message => 'Die Fahrt oder ihre Route wurde zwischenzeitlich geändert. Bitte versuche es erneut.', status => 400);
	}

	$self->journeys->set_polyline(
		db           => $db,
		uid          => $uid,
		journey_id   => $journey_id,
		edited       => ($fresh->{edited} // 0) | 0x0040,
		polyline     => $polyline,
		from_eva     => $route[0][1],
		to_eva       => $route[-1][1],
		source       => 'gpx',
	);
	$tx->commit;
	return $self->redirect_to("/journey/${journey_id}");
}

sub add_journey_form {
	my ($self) = @_;
	my $action = $self->param('action') // '';
	return if $action =~ /\A(?:save|save_template|delete_template)\z/
	  && !$self->require_form_write;

	my $user = $self->current_user;
	my $uid  = $user->{id};
	my %source = journey_add_source($self->param('connect_from'), $self->param('repeat_from'));
	my $connect_from = $source{connect_from};
	my $repeat_from = $source{repeat_from};
	$self->stash(journey_add_source => \%source);
	if ($repeat_from) {
		$self->stash(repeat_osm => !!$self->osm_jobs->correction_track(
			undef, $uid, $repeat_from, 0));
	}

	$self->stash( backend_id => $user->{backend_id}, with_journey_templates => 1 );

	my $profile = $self->users->get_profile( uid => $uid ) // {
		bio      => { markdown => q{}, html => q{} },
		metadata => [],
	};
	$profile->{journey_templates} //= [];
	$self->stash( journey_templates => $profile->{journey_templates} );

	# A connection journey reuses only the previous destination and date.
	# Train details and times deliberately remain empty.
	if ( not $self->param('action') and $connect_from ) {
		my $previous = $self->journeys->get_single(
			uid           => $uid,
			journey_id    => $connect_from,
			with_datetime => 1,
		);
		if ($previous) {
			$self->param( dep_station  => $previous->{to_name} );
			$self->param( journey_date => $previous->{rt_departure}->ymd );
			$self->stash( connection_from => $previous->{id} );
		}
	}
	elsif ( not $self->param('action') and $repeat_from ) {
		my $previous = $self->journeys->get_single(
			uid           => $uid,
			journey_id    => $repeat_from,
			with_datetime => 1,
			verbose       => 1,
		);
		if ($previous) {
			my $previous_user_data = $previous->{user_data} // {};
			my $train = $previous->{type};
			$train .= ' ' . $previous->{line} if $previous->{line};
			$train .= ' ' . $previous->{no};
			$self->param( train       => $train );
			$self->param( dep_station => $previous->{from_name} );
			$self->param( arr_station => $previous->{to_name} );
			$self->param( operator => $previous_user_data->{operator} // q{} );
			$self->param( time_quality => $previous_user_data->{time_quality} // 'timetable' );
			$self->param( comment => $previous_user_data->{comment} // q{} );
			my @route = map { $_->[0] } @{ $previous->{route} // [] };
			$self->param( route => join "\n", @route );
			$self->stash( repeated_from => $previous->{id} );
		}
	}

	if ( ( $self->param('action') // q{} ) eq 'save_template' ) {
		my $name = $self->param('template_name') // q{};
		$name =~ s{^\s+|\s+$}{}g;
		if ( not length($name) or length($name) > 48 ) {
			$self->render(
				'add_journey',
				with_autocomplete => 1,
				error => 'Bitte einen Vorlagennamen mit maximal 48 Zeichen eingeben.',
			);
			return;
		}
		if ( not( $self->param('train') and $self->param('dep_station') and $self->param('arr_station') ) ) {
			$self->render(
				'add_journey',
				with_autocomplete => 1,
				error => 'Für eine Vorlage müssen Zug, Start und Ziel ausgefüllt sein.',
			);
			return;
		}

		my $next_id = 1;
		for my $template ( @{ $profile->{journey_templates} } ) {
			$next_id = $template->{id} + 1
			  if ( ( $template->{id} // 0 ) >= $next_id );
		}
		my $template = {
			id           => $next_id,
			name         => $name,
			train        => substr( $self->param('train'), 0, 64 ),
			dep_station  => substr( $self->param('dep_station'), 0, 100 ),
			arr_station  => substr( $self->param('arr_station'), 0, 100 ),
			operator     => substr( $self->param('operator') // q{}, 0, 100 ),
			time_quality => $self->param('time_quality') // 'timetable',
			route        => substr( $self->param('route') // q{}, 0, 4000 ),
			comment      => substr( $self->param('comment') // q{}, 0, 500 ),
		};
		push( @{ $profile->{journey_templates} }, $template );
		if ( @{ $profile->{journey_templates} } > 20 ) {
			shift( @{ $profile->{journey_templates} } );
		}
		$self->users->update_profile(
			uid     => $uid,
			profile => { journey_templates => $profile->{journey_templates} },
		);
		$self->stash(
			journey_templates => $profile->{journey_templates},
			template_saved   => 1,
		);
		$self->render( 'add_journey', with_autocomplete => 1, error => undef );
		return;
	}
	elsif ( ( $self->param('action') // q{} ) eq 'delete_template' ) {
		my $template_id = $self->param('template_id');
		if ( defined $template_id and $template_id =~ m{^\d+$} ) {
			@{ $profile->{journey_templates} } = grep {
				( $_->{id} // -1 ) != $template_id
			} @{ $profile->{journey_templates} };
			$self->users->update_profile(
				uid     => $uid,
				profile => { journey_templates => $profile->{journey_templates} },
			);
		}
		$self->stash( journey_templates => $profile->{journey_templates} );
		$self->render( 'add_journey', with_autocomplete => 1, error => undef );
		return;
	}

	if ( ( $self->param('action') // q{} ) eq 'save' ) {
		my $parser = DateTime::Format::Strptime->new(
			pattern   => '%FT%H:%M',
			locale    => 'de_DE',
			time_zone => 'Europe/Berlin'
		);
		my %opt;
		my $error;

		my @parts = split( qr{\s+}, $self->param('train') // q{} );
		if ( @parts == 2 ) {
			@opt{ 'train_type', 'train_no' } = @parts;
		}
		elsif ( @parts == 3 ) {
			@opt{ 'train_type', 'train_line', 'train_no' } = @parts;
		}
		else {
			$error = 'Fahrt muss als „Typ Nummer“ oder „Typ Linie Nummer“ eingegeben werden.';
		}

		my $quality = $self->param('time_quality') // 'timetable';
		if ( not $error and $quality !~ m{^(?:actual|timetable|estimated)$} ) {
			$error = 'Ungültige Zeitqualität.';
		}

		# Quick mode: one date and two times. The entered values are stored as
		# both scheduled and real times; the quality field records their source.
		my $quick_times = 0;
		if ( not $error ) {
			my $date = $self->param('journey_date') // q{};
			my $dep  = $self->param('departure_time') // q{};
			my $arr  = $self->param('arrival_time') // q{};
			if ( $date =~ m{^\d{4}-\d{2}-\d{2}$}
				and $dep =~ m{^\d{2}:\d{2}$}
				and $arr =~ m{^\d{2}:\d{2}$} )
			{
				$quick_times = 1;
				my $arrival_date = $date;
				# In quick mode, an arrival clock time earlier than departure means
				# the journey crossed midnight. Extended mode allows explicit dates.
				if ( $arr lt $dep ) {
					my $next_day = DateTime::Format::Strptime->new(
						pattern   => '%Y-%m-%d',
						time_zone => 'Europe/Berlin',
					)->parse_datetime($date);
					if ($next_day) {
						$next_day->add( days => 1 );
						$arrival_date = $next_day->ymd;
					}
				}
				for my $pair (
					[ sched_departure => "${date}T${dep}" ],
					[ rt_departure    => "${date}T${dep}" ],
					[ sched_arrival   => "${arrival_date}T${arr}" ],
					[ rt_arrival      => "${arrival_date}T${arr}" ],
				  )
				{
					$opt{ $pair->[0] } = $parser->parse_datetime( $pair->[1] );
					if ( not $opt{ $pair->[0] } ) {
						$error = 'Datum oder Uhrzeit ist ungültig.';
						last;
					}
				}
			}
			elsif ( not( $self->param('sched_departure') and $self->param('sched_arrival') ) ) {
				$error = 'Bitte Datum, Abfahrtszeit und Ankunftszeit ausfüllen oder die erweiterten Zeitfelder verwenden.';
			}
		}

		# Extended mode may override any quick-mode timestamp with a separate
		# timetable or actual value.
		if ( not $error ) {
			for my $key (qw(sched_departure rt_departure sched_arrival rt_arrival)) {
				my $value = $self->param($key);
				if ($value) {
					my $datetime = $parser->parse_datetime($value);
					if ( not $datetime ) {
						$error = "${key}: Ungültiges Datums-/Zeitformat";
						last;
					}
					$opt{$key} = $datetime;
				}
			}
		}

		if ( not $error ) {
			$opt{rt_departure} //= $opt{sched_departure};
			$opt{rt_arrival}   //= $opt{sched_arrival};
			for my $key (qw(dep_station arr_station route cancelled)) {
				$opt{$key} = $self->param($key);
			}
			if ( $opt{route} ) {
				$opt{route} = [ split( qr{\r?\n\r?}, $opt{route} ) ];
			}
			my %user_data;
			$user_data{operator} = $self->param('operator')
			  if $self->param('operator');
			$user_data{comment} = $self->param('comment')
			  if $self->param('comment');
			$user_data{time_quality} = $quality;
			if ($quality eq 'actual') {
				for my $pair ([dep => 'departure'], [arr => 'arrival']) {
					my ($which, $field) = @$pair;
					$user_data{time_comparison}{$which} = 1
					  if $self->param("sched_$field")
					  && ($quick_times || $self->param("rt_$field"));
				}
			}
			$opt{user_data} = \%user_data;

			my $db = $self->pg->db;
			my $tx = $db->begin;
			my $reuse_requested = $repeat_from && ($self->param('reuse_osm') // '') eq '1';
			# Match correction adoption's journey-before-statistics lock order.
			my $reuse_source = $reuse_requested
			  && $self->osm_jobs->correction_track($db, $uid, $repeat_from, 1);

			$opt{db}         = $db;
			$opt{uid}        = $uid;
			$opt{backend_id} = $user->{backend_id};

			my ( $journey_id, $add_error ) = $self->journeys->add(%opt);
			$error = $add_error;

			if ( not $error ) {
				my $journey = $self->journeys->get_single(
					uid        => $uid,
					db         => $db,
					journey_id => $journey_id,
					verbose    => 1
				);
				$error = $self->journeys->sanity_check($journey);
			}

			if ($error) {
				undef $tx; # Discard the uncommitted journey and distance/cache changes.
			}
			else {
				my $reuse_message;
				if ($reuse_requested) {
					my $reused = $reuse_source && $self->journeys->reuse_osm_polyline(
						db => $db, uid => $uid, source_id => $repeat_from,
						journey_id => $journey_id);
					$reuse_message = $reused
					  ? 'Die gespeicherte Route der vorherigen Fahrt wurde übernommen.'
					  : 'Die vorherige Route passt nicht mehr oder ist nicht verfügbar. Die Fahrt wurde ohne Route gespeichert.';
				}
				$tx->commit;
				$self->flash(osm_correction_message => $reuse_message) if $reuse_message;
				$self->redirect_to("/journey/${journey_id}");
				return;
			}
		}

		$self->render(
			'add_journey',
			with_autocomplete => 1,
			status            => 400,
			error             => $error,
		);
		return;
	}

	$self->render(
		'add_journey',
		with_autocomplete => 1,
		error             => undef,
	);
}

sub add_intransit_form {
	my ($self) = @_;
	return if ($self->param('action') // '') eq 'save'
	  && !$self->require_form_write;

	$self->stash( backend_id => $self->current_user->{backend_id} );

	if ( $self->param('action') and $self->param('action') eq 'save' ) {
		my $parser = DateTime::Format::Strptime->new(
			pattern   => '%FT%H:%M',
			locale    => 'de_DE',
			time_zone => 'Europe/Berlin'
		);
		my $time_parser = DateTime::Format::Strptime->new(
			pattern   => '%H:%M',
			locale    => 'de_DE',
			time_zone => 'Europe/Berlin'
		);
		my %opt;
		my %trip;

		my @parts = split( qr{\s+}, $self->param('train') );

		if ( @parts == 2 ) {
			@trip{ 'train_type', 'train_no' } = @parts;
		}
		elsif ( @parts == 3 ) {
			@trip{ 'train_type', 'train_line', 'train_no' } = @parts;
		}
		else {
			$self->render(
				'add_intransit',
				with_autocomplete => 1,
				status            => 400,
				error             =>
'Fahrt muss als „Typ Nummer“ oder „Typ Linie Nummer“ eingegeben werden.'
			);
			return;
		}

		for my $key (qw(sched_departure sched_arrival)) {
			if ( $self->param($key) ) {
				my $datetime = $parser->parse_datetime( $self->param($key) );
				if ( not $datetime ) {
					$self->render(
						'add_intransit',
						with_autocomplete => 1,
						status            => 400,
						error => "${key}: Ungültiges Datums-/Zeitformat"
					);
					return;
				}
				$trip{$key} = $datetime;
			}
		}

		for my $key (qw(dep_station arr_station route comment)) {
			$trip{$key} = $self->param($key);
		}

		$opt{backend_id} = $self->current_user->{backend_id};

		my $dep_stop = $self->stations->search( $trip{dep_station},
			backend_id => $opt{backend_id} );
		my $arr_stop = $self->stations->search( $trip{arr_station},
			backend_id => $opt{backend_id} );

		if ( defined $trip{route} ) {
			$trip{route} = [ split( qr{\r?\n\r?}, $trip{route} ) ];
		}

		my $route_has_start = 0;
		my $route_has_stop  = 0;

		for my $station ( @{ $trip{route} || [] } ) {
			if (   $station eq $dep_stop->{name}
				or $station eq $dep_stop->{eva} )
			{
				$route_has_start = 1;
			}
			if (   $station eq $arr_stop->{name}
				or $station eq $arr_stop->{eva} )
			{
				$route_has_stop = 1;
			}
		}

		my @route;

		if ( not $route_has_start ) {
			push(
				@route,
				[
					$dep_stop->{name},
					$dep_stop->{eva},
					{
						lat => $dep_stop->{lat},
						lon => $dep_stop->{lon},
					}
				]
			);
		}

		if ( $trip{route} ) {
			my @unknown_stations;
			my $prev_ts = $trip{sched_departure};
			for my $station ( @{ $trip{route} } ) {
				my $ts;
				my %station_data;
				if ( $station
					=~ m{ ^ (?<stop> [^@]+? ) \s* [@] \s* (?<timestamp> .+ ) $ }x
				  )
				{
					$station = $+{stop};

					# attempt to parse "07:08" short timestamp first
					$ts = $time_parser->parse_datetime( $+{timestamp} );
					if ($ts) {

						# fill in last stop's (or at the first stop, our departure's)
						# date to complete the datetime
						$ts = $ts->set(
							year  => $prev_ts->year,
							month => $prev_ts->month,
							day   => $prev_ts->day
						);

						# if we go back in time with this, assume we went
						# over midnight and add a day, e.g. in case of a stop
						# at 23:00 followed by one at 01:30
						if ( $ts < $prev_ts ) {
							$ts = $ts->add( days => 1 );
						}
					}
					else {
						# do a full datetime parse
						$ts = $parser->parse_datetime( $+{timestamp} );
					}
					if ( $ts and $ts >= $prev_ts ) {
						$station_data{sched_arr} = $ts->epoch;
						$station_data{sched_dep} = $ts->epoch;
						$prev_ts                 = $ts;
					}
					else {
						$self->render(
							'add_intransit',
							with_autocomplete => 1,
							status            => 400,
							error => "Ungültige Zeitangabe: $+{timestamp}"
						);
						return;
					}
				}
				my $station_info = $self->stations->search( $station,
					backend_id => $opt{backend_id} );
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

			if ( @unknown_stations == 1 ) {
				$self->render(
					'add_intransit',
					with_autocomplete => 1,
					status            => 400,
					error => "Unbekannter Unterwegshalt: $unknown_stations[0]"
				);
				return;
			}
			elsif (@unknown_stations) {
				$self->render(
					'add_intransit',
					with_autocomplete => 1,
					status            => 400,
					error             => 'Unbekannte Unterwegshalte: '
					  . join( ', ', @unknown_stations )
				);
				return;
			}
		}

		if ( not $route_has_stop ) {
			push(
				@route,
				[
					$arr_stop->{name},
					$arr_stop->{eva},
					{
						lat => $arr_stop->{lat},
						lon => $arr_stop->{lon},
					}
				]
			);
		}

		for my $station (@route) {
			if (   $station->[0] eq $dep_stop->{name}
				or $station->[1] eq $dep_stop->{eva} )
			{
				$station->[2]{sched_dep} = $trip{sched_departure}->epoch;
			}
			if (   $station->[0] eq $arr_stop->{name}
				or $station->[1] eq $arr_stop->{eva} )
			{
				$station->[2]{sched_arr} = $trip{sched_arrival}->epoch;
			}
		}

		my $error;
		my $db = $self->pg->db;
		my $tx = $db->begin;

		$trip{dep_id} = $dep_stop->{eva};
		$trip{arr_id} = $arr_stop->{eva};
		$trip{route}  = \@route;

		$opt{db}     = $db;
		$opt{manual} = \%trip;
		$opt{uid}    = $self->current_user->{id};

		if ( not defined $trip{dep_id} ) {
			$error = "Unknown departure stop '$trip{dep_station}'";
		}
		elsif ( not defined $trip{arr_id} ) {
			$error = "Unknown arrival stop '$trip{arr_station}'";
		}
		elsif ( $trip{sched_arrival} <= $trip{sched_departure} ) {
			$error = 'Ankunftszeit muss nach Abfahrtszeit liegen';
		}
		else {
			$error = $self->in_transit->add(%opt);
		}

		if ($error) {
			$self->render(
				'add_intransit',
				with_autocomplete => 1,
				status            => 400,
				error             => $error,
			);
		}
		else {
			$tx->commit;
			$self->redirect_to('/');
		}
	}
	else {
		$self->render(
			'add_intransit',
			with_autocomplete => 1,
			error             => undef
		);
	}
}

1;
