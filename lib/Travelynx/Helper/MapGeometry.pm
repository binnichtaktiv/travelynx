package Travelynx::Helper::MapGeometry;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';
use Digest::SHA qw(sha256_hex);
use JSON::PP ();
use Scalar::Util qw(looks_like_number);
use Travelynx::Helper::OSMRoute qw(ridden_indices);

our @EXPORT_OK = qw(geometry_key track_state ride_polyline_indices journey_map_stops map_script_json valid_latlon);

# Exact coordinate sequence, independent of direction and station metadata.
# The same endpoints and point count are not enough to establish equality.
sub geometry_key {
	my ($coordinates) = @_;
	my $json = JSON::PP->new->utf8;
	my $forward = $json->encode($coordinates);
	my $backward = $json->encode([reverse @$coordinates]);
	return sha256_hex($forward lt $backward ? $forward : $backward);
}

# Exact marker matching shared by distance, map and GPX export. The OSM
# router always emits the full route; an uploaded GPX may contain only
# the ridden section, including the second occurrence on a ring line.
sub ride_polyline_indices {
	my ($journey, $start, $end) = @_;
	my $route = $journey->{route};
	return unless ref $route eq 'ARRAY' && ref $journey->{polyline} eq 'ARRAY'
		&& defined $start && defined $end && $start >= 0
		&& $end > $start && $end <= $#$route;
	my $indices = ridden_indices($journey, $start, $end);
	return $indices if $indices;
	my @ride = @$route[$start .. $end];
	$indices = ridden_indices({%$journey, route => \@ride}, 0, $#ride);
	return $indices if $indices;

	# Backend tracks may mark additional stations. Allow an endpoint
	# fallback only when the ride endpoints are unique in both sequences
	# and the stored geometry points in the direction of travel.
	my ($from, $to) = ($route->[$start][1], $route->[$end][1]);
	return unless defined $from && defined $to;
	return unless (grep { defined $_->[1] && $_->[1] == $from } @$route) == 1
		&& (grep { defined $_->[1] && $_->[1] == $to } @$route) == 1;
	my @from = _endpoint_markers($journey, $from, $journey->{from_eva});
	my @to = _endpoint_markers($journey, $to, $journey->{to_eva});
	return unless @from == 1 && @to == 1 && $from[0] < $to[0];
	return [$from[0], $to[0]];
}

sub track_state {
	my ($journey, $start, $end) = @_;
	my $track = $journey->{polyline};
	return 'missing' if !defined $track || (ref $track eq 'ARRAY' && !@$track);
	return 'incompatible' unless ref $track eq 'ARRAY'
		&& !grep { ref $_ ne 'ARRAY' || !valid_latlon([$_->[1], $_->[0]]) } @$track;
	my $indices = ride_polyline_indices($journey, $start, $end);
	return 'incompatible' unless $indices;
	for my $i ($indices->[0]+1 .. $indices->[1]) {
		return 'usable' if $track->[$i][0] != $track->[$i-1][0]
			|| $track->[$i][1] != $track->[$i-1][1];
	}
	return 'incompatible';
}

sub _endpoint_markers {
	my ($journey, $eva, $alias) = @_;
	my $polyline = $journey->{polyline};
	my @matches = grep { defined $polyline->[$_][2]
		&& $polyline->[$_][2] == $eva } 0 .. $#$polyline;
	return @matches if @matches || !defined $alias || $alias == $eva;
	# A different EVA can describe the same station (the route occurrence
	# was identified by name). Do not use the alias if it also names a
	# separate stop somewhere else in this route.
	return if grep { defined $_->[1] && $_->[1] == $alias } @{$journey->{route}};
	return grep { defined $polyline->[$_][2]
		&& $polyline->[$_][2] == $alias } 0 .. $#$polyline;
}

# Only finite, geographical coordinates are sent to Leaflet.
sub valid_latlon {
	my ($p) = @_;
	return ref $p eq 'ARRAY' && looks_like_number($p->[0])
		&& looks_like_number($p->[1]) && $p->[0] >= -90 && $p->[0] <= 90
		&& $p->[1] >= -180 && $p->[1] <= 180;
}

sub _stop_coords {
	my ($stop) = @_;
	my $data = $stop->[2] // {};
	return [$data->{lat}, $data->{lon}];
}

# Clockwise from north, using the first distinct point of the ridden line.
# Skip coincident vertices and tiny platform offsets.
sub _departure_bearing {
	my ($origin, $points) = @_;
	my $rad = atan2(0, -1) / 180;
	my $bearing;
	for my $point (@$points) {
		next unless valid_latlon($point);
		my $dy = $point->[0] - $origin->[0];
		my $dx = $point->[1] - $origin->[1];
		$dx -= 360 if $dx > 180;
		$dx += 360 if $dx < -180;
		$dx *= cos($origin->[0] * $rad);
		next unless $dx || $dy;
		$bearing = atan2($dx, $dy) / $rad;
		last if $dx * $dx + $dy * $dy >= (30 / 111195)**2;
	}
	return $bearing;
}

# Route entries, not arbitrary marked track nodes, define actual stops.
# The track is the already selected section in travel direction (lon,lat,EVA).
sub journey_map_stops {
	my ($journey, $start, $end, $track) = @_;
	my $route = $journey->{route} // [];
	my @ride = defined $start && defined $end && $start >= 0
		&& $end > $start && $end <= $#$route ? @$route[$start .. $end] : ();
	my @path = $track ? map { [$_->[1], $_->[0]] } @$track
		: map { _stop_coords($_) } @ride;
	my @matching_points = $track ? grep { defined $_->[2] } @$track : ();
	my $exact = @ride && @matching_points == @ride;
	if ($exact) {
		for my $i (0 .. $#ride) {
			if (!defined $ride[$i][1] || $ride[$i][1] != $matching_points[$i][2]) {
				$exact = 0;
				last;
			}
		}
	}

	my @result;
	for my $kind (qw(start end)) {
		my $from = $kind eq 'start';
		my $name = $from ? ($journey->{from_name} // $journey->{dep_name})
			: ($journey->{to_name} // $journey->{arr_name});
		next unless defined $name && length $name;
		my $coord = $from ? ($journey->{from_latlon} // $journey->{dep_latlon})
			: ($journey->{to_latlon} // $journey->{arr_latlon});
		my $index = $from ? 0 : -1;
		$coord = $path[$index] if @path && valid_latlon($path[$index]);
		next unless valid_latlon($coord);
		my $marker = {kind => $kind, name => $name, latlon => $coord};
		$marker->{bearing} = _departure_bearing($coord, \@path) if $from;
		push @result, $marker;
	}
	if (@result == 2 && !defined $result[0]{bearing} && !@path) {
		$result[0]{bearing} = _departure_bearing($result[0]{latlon}, [$result[1]{latlon}]);
	}
	for my $i (1 .. $#ride - 1) {
		my $stop = $ride[$i];
		next if ($stop->[2] // {})->{isCancelled};
		my $coord = $exact ? [$matching_points[$i][1], $matching_points[$i][0]]
			: _stop_coords($stop);
		next unless valid_latlon($coord);
		push @result, {kind => 'stop', name => $stop->[0], latlon => $coord};
	}
	return \@result;
}

# ASCII JSON for inline scripts. In particular, a station name must not be
# able to terminate a script element or be interpreted as HTML in a popup.
sub map_script_json {
	my ($data) = @_;
	my $json = JSON::PP->new->ascii->allow_nonref->encode($data);
	$json =~ s/([<>&])/sprintf('\\u%04x', ord($1))/ge;
	return $json;
}

1;
