package Travelynx::Helper::OSMRoute;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';
use Scalar::Util qw(looks_like_number);
use Digest::SHA qw(sha256_hex);
use JSON::PP ();

our @EXPORT_OK = qw(routing_profile route_request reconstruction_request polyline_from_result ride_result_polyline
  correction_snapshot correction_route correction_polyline ridden_coordinates ridden_indices
  route_signature correction_plan correction_plan_polyline saved_corrections job_corrections valid_segment);

sub routing_profile {
	my ($type, $line) = @_;
	$type = uc( $type // '' );
	$type =~ s/^\s+|\s+$//g;
	return undef if $type =~ /\A(?:BUS|B|SEV|FERRY|F\x{e4}HRE|SHIP)\z/i;
	return 'rail' if $type =~ /\A(?:ICE|IC|EC|RE|RB|IRE|S|S-Bahn|RJ|RJX|NJ|EN|TGV|FLX)\z/i;
	return 'tram' if $type =~ /\A(?:TRAM|STR|STRASSENBAHN|STADTBAHN)\z/i;
	return 'subway' if $type =~ /\A(?:U|U-Bahn|SUBWAY|METRO)\z/i;
	# Backend type can be the operator (ME, NX, ERB). Recognize only
	# unambiguous passenger railway service designations as a fallback.
	return 'rail' if ($line // '') =~ /\A\s*(?:ICE|IC|EC|RE|RB|IRE|S|RJ|RJX|NJ|EN|TGV|FLX)\s*[0-9]+[A-Z]?\s*\z/i;
	return 'auto';
}

# Keep the entire train route, including repeated stops. The distance and
# map consumers identify occurrences using the full route and EVA markers.
sub route_request {
	my ( $route, $profile ) = @_;
	my @stops;
	for my $stop (@$route) {
		my $data = $stop->[2] // {};
		if ( not defined $stop->[1] or not defined $data->{lat}
			or not defined $data->{lon} or not looks_like_number($data->{lat})
			or not looks_like_number($data->{lon}) ) {
			return ( undef, 'Mindestens ein Halt hat keine Koordinaten' );
		}
		push @stops, [ 0 + $data->{lat}, 0 + $data->{lon} ];
	}
	return ( { stops => \@stops, profile => $profile }, undef );
}

# Retain the full train route when possible. Null entries outside the
# ridden interval tell the Python process to go directly to that interval.
sub reconstruction_request {
	my ($route, $profile, $start, $end) = @_;
	return (undef, 'Start/Ziel nicht in Route gefunden')
		if $start < 0 || $end <= $start || $end > $#$route;
	my ($ride, $reason) = route_request([@$route[$start .. $end]], $profile);
	return (undef, $reason) unless $ride;
	my @coords;
	for my $stop (@$route) {
		my ($request) = route_request([$stop], $profile);
		my $coord = $request ? $request->{stops}[0] : undef;
		$coord = undef if $coord && !($coord->[0] >= -90 && $coord->[0] <= 90
			&& $coord->[1] >= -180 && $coord->[1] <= 180);
		push @coords, $coord;
	}
	return (undef, 'Mindestens ein Halt hat keine Koordinaten')
		if grep { !defined $_ } @coords[$start .. $end];
	return ({stops => \@coords, profile => $profile, ride => [$start, $end]}, undef);
}

# Never accept a router response covering a different section than requested.
sub ride_result_polyline {
	my ($result, $route, $start, $end) = @_;
	my $offset = 0;
	if (ref $result eq 'HASH' && $result->{ok} && exists $result->{route_scope}) {
		my $scope = $result->{route_scope};
		return (undef, 'Ungültige Haltezuordnung') unless defined $start && defined $end
			&& ref $scope eq 'ARRAY' && @$scope == 2
			&& ($scope->[0] // '') =~ /\A[0-9]+\z/ && ($scope->[1] // '') =~ /\A[0-9]+\z/
			&& $scope->[0] == $start && $scope->[1] == $end
			&& $end <= $#$route && $start < $end;
		$offset = $start;
		$route = [@$route[$start .. $end]];
	}
	my ($polyline, $reason) = polyline_from_result($result, $route);
	return ($polyline, $reason, $offset);
}

sub polyline_from_result {
	my ( $result, $route ) = @_;
	if ( ref $result ne 'HASH' or not $result->{ok} or not $result->{polyline} ) {
		my $reason = ref $result eq 'HASH' ? $result->{reason} : undef;
		return ( undef, $reason // 'OSM-Router konnte die Strecke nicht berechnen' );
	}
	return ( undef, 'Ungültige Router-Koordinaten' )
	  if ref $result->{polyline} ne 'ARRAY';
	for my $point ( @{ $result->{polyline} } ) {
		return ( undef, 'Ungültige Router-Koordinaten' )
		  if ref $point ne 'ARRAY' or @$point != 2
		  or not looks_like_number($point->[0]) or not looks_like_number($point->[1])
		  or not ($point->[0] >= -90 and $point->[0] <= 90
		  and $point->[1] >= -180 and $point->[1] <= 180);
	}
	# Python [lat, lon] -> stored [lon, lat, optional EVA]. Never change
	# this conversion without checking all map and distance consumers.
	my @polyline = map { [ 0 + $_->[1], 0 + $_->[0] ] } @{ $result->{polyline} };
	return ( undef, 'Ungültige Haltezuordnung' )
	  if @polyline < 2 or ref $result->{stop_indices} ne 'ARRAY'
	  or @{ $result->{stop_indices} } != @$route;
	my $previous = -1;
	for my $i ( 0 .. $#$route ) {
		my $index = $result->{stop_indices}[$i];
		return ( undef, 'Ungültige Haltezuordnung' )
		  if not defined $index or $index !~ /\A[0-9]+\z/
		  or $index <= $previous or $index > $#polyline;
		$polyline[$index][2] = $route->[$i][1];
		$previous = $index;
	}
	return ( \@polyline, undef );
}

# A draft can only be adopted against the same geometry, full route and
# ridden stop occurrences. Exclude unrelated edits (e.g. comments).
sub correction_snapshot {
	my ($journey, $track, $start, $end) = @_;
	return sha256_hex(JSON::PP->new->canonical->utf8->encode([
		$track->{polyline_id}, $journey->{polyline}, $journey->{route},
		@{$journey}{qw(from_eva to_eva sched_dep_ts sched_arr_ts rt_dep_ts rt_arr_ts type backend_id)},
		$start, $end,
	]));
}

# The signature deliberately ignores names, train numbers and timestamps.
# Match the entire stop sequence, coordinates, backend, profile and ride.
sub route_signature {
	my ($journey, $start, $end) = @_;
	my $route = $journey->{route};
	my $profile = routing_profile($journey->{type});
	return undef if not defined $profile or not defined $journey->{from_eva}
	  or not defined $journey->{to_eva} or $start < 0 or $end <= $start
	  or $end > $#$route;
	my ($request) = route_request($route, $profile);
	if (!$request) {
		($request) = route_request([@$route[$start .. $end]], $profile);
		return undef unless $request;
		return sha256_hex(JSON::PP->new->canonical->utf8->encode([
			'partial', 0 + ($journey->{backend_id} // 0), $profile, 0 + $start, 0 + $end,
			0 + $journey->{from_eva}, 0 + $journey->{to_eva},
			[map { 0 + $_->[1] } @$route[$start .. $end]], $request->{stops},
		]));
	}
	return sha256_hex(JSON::PP->new->canonical->utf8->encode([
		0 + ($journey->{backend_id} // 0), $profile, 0 + $start, 0 + $end,
		0 + $journey->{from_eva}, 0 + $journey->{to_eva},
		[map { 0 + $_->[1] } @$route], $request->{stops},
	]));
}

sub valid_segment {
	my ($route, $start, $end, $segment) = @_;
	return defined $segment && $segment =~ /\A(?:0|[1-9][0-9]*)\z/
	  && $start >= 0 && $end <= $#$route && $segment >= $start && $segment < $end;
}

# Expand every corrected segment, preserving original occurrence order.
# Return the expanded route and positions of routing-only stops.
sub correction_plan {
	my ($route, $start, $end, $constraints) = @_;
	return if ref $constraints ne 'HASH' or $start < 0 or $end <= $start or $end > $#$route;
	for my $segment (keys %$constraints) {
		my $vias = $constraints->{$segment};
		return if not valid_segment($route, $start, $end, $segment)
		  or ref $vias ne 'ARRAY' or not @$vias;
	}
	my (@expanded, @via_indices);
	for my $i (0 .. $#$route) {
		push @expanded, $route->[$i];
		for my $via (@{$constraints->{$i} // []}) {
			push @via_indices, scalar @expanded;
			push @expanded, $via;
		}
	}
	return (\@expanded, \@via_indices);
}

sub correction_plan_polyline {
	my ($result, $expanded, $via_indices, $start, $end) = @_;
	my ($polyline, $reason, $offset) = ride_result_polyline($result, $expanded, $start, $end);
	return (undef, $reason) if not $polyline;
	for my $i (@$via_indices) {
		pop @{ $polyline->[ $result->{stop_indices}[$i - $offset] ] };
	}
	return ($polyline, undef);
}

# Ignore metadata if the route has changed since it was attached.
sub saved_corrections {
	my ($journey, $track, $start, $end) = @_;
	my $metadata = $track->{source_metadata};
	my $saved = ref $metadata eq 'HASH' ? $metadata->{correction} : undef;
	my $signature = route_signature($journey, $start, $end);
	return {} if not defined $signature or ref $saved ne 'HASH'
	  or ($saved->{version} // 0) != 1
	  or ($saved->{route_signature} // '') ne $signature;
	my ($expanded) = correction_plan($journey->{route}, $start, $end, $saved->{constraints});
	return $expanded ? $saved->{constraints} : {};
}

# Compatibility for jobs queued before multi-segment support.
sub job_corrections {
	my ($request) = @_;
	return $request->{constraints} if exists $request->{constraints};
	return { $request->{segment} => $request->{vias} };
}

# Single-segment helpers retained as wrappers.
sub correction_route {
	my ($route, $start, $end, $segment, $vias) = @_;
	return undef if not valid_segment($route, $start, $end, $segment);
	my ($expanded) = correction_plan($route, $start, $end, {$segment => $vias});
	return $expanded;
}

sub correction_polyline {
	my ($result, $expanded, $segment, $via_count) = @_;
	return correction_plan_polyline($result, $expanded,
		[$segment + 1 .. $segment + $via_count]);
}

# Select exact ride occurrences by matching the full ordered EVA marker list.
# This is also safe for ring lines and repeated stations.
sub ridden_indices {
	my ($journey, $start, $end) = @_;
	my $route = $journey->{route};
	my $polyline = $journey->{polyline};
	return undef if not $polyline or $start < 0 or $end <= $start or $end > $#$route;
	my @markers = grep { defined $polyline->[$_][2] } 0 .. $#$polyline;
	return undef if @markers != @$route;
	for my $i (0 .. $#$route) {
		return undef if not defined $route->[$i][1]
		  or $polyline->[$markers[$i]][2] != $route->[$i][1];
	}
	return [$markers[$start], $markers[$end]];
}

sub ridden_coordinates {
	my ($journey, $start, $end, $scope) = @_;
	my $indices = ridden_indices($journey, $start, $end);
	if (!$indices && ref $scope eq 'ARRAY' && @$scope == 2
		&& defined $scope->[0] && defined $scope->[1] && $scope->[0] == $start && $scope->[1] == $end && $start >= 0 && $end > $start && $end <= $#{$journey->{route}}) {
		my @ride = @{$journey->{route}}[$start .. $end];
		$indices = ridden_indices({%$journey, route => \@ride}, 0, $#ride);
	}
	return unless $indices;
	return [map { [$_->[1], $_->[0]] } @{$journey->{polyline}}[$indices->[0] .. $indices->[1]]];
}

1;
