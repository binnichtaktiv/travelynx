package Travelynx::Helper::GPXExport;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;
use Exporter 'import';
use Encode qw(encode_utf8);
use POSIX qw(strftime floor);
use Scalar::Util qw(looks_like_number);
use Unicode::Normalize qw(NFKD);
use Travelynx::Helper::JourneyDetails qw(journey_time_pair journey_duration);
use Travelynx::Helper::MapGeometry qw(ride_polyline_indices);
use Travelynx::Helper::TrainLabel qw(train_label);

our @EXPORT_OK = qw(prepare_gpx prepare_daily_gpx);

use constant EARTH_RADIUS_M => 6_371_000;
use constant RDP_TOLERANCE_M => 10;

my $radians = atan2(0, -1) / 180;
my $meters_per_degree = EARTH_RADIUS_M * $radians;

# Match the markers in the same order as the map, including repeated stops.
# A GPX upload may contain only the ridden section, not the full train route.
sub _section {
	my ($journey, $start, $end) = @_;
	my $polyline = $journey->{polyline};
	my $indices = ride_polyline_indices($journey, $start, $end) or return;
	return [@$polyline[$indices->[0] .. $indices->[1]]];
}

sub _valid_coordinate {
	my ($p) = @_;
	return ref $p eq 'ARRAY' && looks_like_number($p->[0])
		&& looks_like_number($p->[1])
		&& $p->[0] >= -180 && $p->[0] <= 180
		&& $p->[1] >= -90 && $p->[1] <= 90;
}

# Angular great-circle distance; the earth radius cancels when calculating
# the fraction of the total distance. This keeps interpolation independent
# of the density of OSM nodes (and works across the antimeridian).
sub _distance {
	my ($a, $b) = @_;
	my $lat1 = $a->[1] * $radians;
	my $lat2 = $b->[1] * $radians;
	my $h = sin(($lat2 - $lat1)/2)**2
		+ cos($lat1) * cos($lat2) * sin(($b->[0] - $a->[0]) * $radians/2)**2;
	$h = 1 if $h > 1;
	$h = 0 if $h < 0;
	return 2 * atan2(sqrt($h), sqrt(1 - $h));
}

sub _cumulative_distances {
	my ($points) = @_;
	my @distance = (0);
	for my $i (1 .. $#$points) {
		push @distance, $distance[-1] + _distance($points->[$i-1], $points->[$i]);
	}
	return \@distance;
}

# Work in the same local metre projection as the standalone Python
# simplifier. Longitude is scaled by cos(latitude at the segment start).
# Unwrap longitude differences so short segments across ±180° work too.
sub _longitude_delta {
	my ($delta) = @_;
	$delta -= 360 if $delta > 180;
	$delta += 360 if $delta < -180;
	return $delta;
}

# Iterative Ramer-Douglas-Peucker. Preserve the existing station markers
# by simplifying between consecutive markers, including both endpoints.
# Compare squared point-to-segment distances to avoid a sqrt per point.
# The explicit stack avoids recursion limits on densely curved tracks.
sub _thin {
	my ($points) = @_;
	my $last = $#$points;
	return $points if $last < 2;
	my @anchors = (0, (grep { defined $points->[$_][2] } 1 .. $last-1), $last);
	my @keep;
	$keep[$_] = 1 for @anchors;
	my @pending = map { [$anchors[$_-1], $anchors[$_]] } 1 .. $#anchors;
	my $epsilon2 = RDP_TOLERANCE_M ** 2;

	while (@pending) {
		my ($start, $end) = @{pop @pending};
		next if $end - $start < 2;
		my ($lon, $lat) = @{$points->[$start]}[0,1];
		my $scale_x = $meters_per_degree * cos($lat * $radians);
		my $x = _longitude_delta($points->[$end][0] - $lon) * $scale_x;
		my $y = ($points->[$end][1] - $lat) * $meters_per_degree;
		my $length2 = $x*$x + $y*$y;
		my ($max2, $split) = (0, undef);
		for my $i ($start+1 .. $end-1) {
			my $px = _longitude_delta($points->[$i][0] - $lon) * $scale_x;
			my $py = ($points->[$i][1] - $lat) * $meters_per_degree;
			my $u = $length2 ? ($px*$x + $py*$y) / $length2 : 0;
			$u = 0 if $u < 0;
			$u = 1 if $u > 1;
			my $distance2 = ($px - $u*$x)**2 + ($py - $u*$y)**2;
			if ($distance2 > $max2) {
				($max2, $split) = ($distance2, $i);
			}
		}
		# Even a tiny nonzero loop must not become a zero-length segment.
		if ($max2 > $epsilon2 || (!$length2 && $max2 > 0)) {
			$keep[$split] = 1;
			push @pending, [$start, $split], [$split, $end];
		}
	}
	return [map { $points->[$_] } grep { $keep[$_] } 0 .. $last];
}


# Match actual route occurrences, not every marked track point. Exact
# ordered sequences also handle repeated stops; when a backend supplies
# extra markers, use only unambiguous stops within the ridden section.
sub _stop_point_indices {
	my ($route, $points) = @_;
	my @marked = grep { defined $points->[$_][2] } 0 .. $#$points;
	if (@marked == @$route && !grep {
		!defined $route->[$_][1] || $route->[$_][1] != $points->[$marked[$_]][2]
	} 0 .. $#$route) {
		return @marked;
	}
	my (%route_count, %matches);
	for my $stop (@$route) {
		$route_count{$stop->[1]}++ if defined $stop->[1];
	}
	for my $i (@marked) {
		push @{$matches{$points->[$i][2]}}, $i;
	}
	my @indices = map {
		my $eva = $_->[1];
		defined $eva && $route_count{$eva} == 1 && @{$matches{$eva} // []} == 1
			? $matches{$eva}[0] : undef
	} @$route;
	# If backend markers conflict with route order, the intermediate
	# mapping cannot establish time anchors safely.
	my $last = -1;
	for my $index (@indices) {
		next unless defined $index;
		return (undef) x @$route if $index <= $last;
		$last = $index;
	}
	return @indices;
}

# Return [point index, arrival, departure] anchors. A missing arrival or
# departure provides one timestamp, not evidence of a dwell. Reject stale,
# reversed or too tightly spaced stop times without moving known endpoints.
# Always reserve one distinct UTC second for every retained track point.
sub _time_anchors {
	my ($route, $points, $prefix, $departure, $arrival) = @_;
	my @indices = _stop_point_indices($route, $points);
	my @anchors = ([0, $departure, $departure]);
	my $omitted = 0;
	for my $i (1 .. $#$route - 1) {
		my $data = $route->[$i][2] // {};
		next if $data->{isCancelled};
		my ($arr, $dep) = @{$data}{"${prefix}_arr", "${prefix}_dep"};
		# Epoch zero is the absent-time sentinel. Do not mix time bases.
		for ($arr, $dep) {
			$_ = undef unless defined $_ && looks_like_number($_) && /\A-?[0-9]+\z/ && $_ != 0;
		}
		next unless defined $arr || defined $dep;
		$arr //= $dep;
		$dep //= $arr;
		my $point = $indices[$i];
		my ($prev_idx, undef, $prev_dep) = @{$anchors[-1]};
		if (!defined $point || $point <= $prev_idx || $point >= $#$points
			|| $arr > $dep || $arr - $prev_dep < $point - $prev_idx
			|| $arrival - $dep < $#$points - $point) {
			$omitted++;
			next;
		}
		push @anchors, [$point, $arr, $dep];
	}
	push @anchors, [$#$points, $arrival, $arrival];
	return (\@anchors, $omitted);
}

# Interpolate only between consecutive anchors. A second point at the
# exact station coordinate represents a known dwell, without changing
# the saved geometry or adding points anywhere else.
sub _timed_points {
	my ($polyline, $distance, $anchors) = @_;
	my @points;
	my $append = sub {
		my ($i, $time) = @_;
		push @points, [@{$polyline->[$i]}[0..2],
			strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($time))];
	};
	$append->(0, $anchors->[0][2]);
	for my $leg (1 .. $#$anchors) {
		my ($start, undef, $dep) = @{$anchors->[$leg - 1]};
		my ($end, $arr, $next_dep) = @{$anchors->[$leg]};
		my $length = $distance->[$end] - $distance->[$start];
		my $previous = $dep;
		for my $i ($start + 1 .. $end) {
			my $progress = $length > 0
				? ($distance->[$i] - $distance->[$start]) / $length
				: ($i - $start) / ($end - $start);
			my $time = $dep + floor(($arr - $dep) * $progress + 0.5);
			my $latest = $arr - ($end - $i);
			$time = $previous + 1 if $time <= $previous;
			$time = $latest if $time > $latest;
			$append->($i, $time);
			$previous = $time;
		}
		$append->($end, $next_dep) if $next_dep > $arr;
	}
	return \@points;
}

sub _filename_part {
	my ($value, $max_bytes) = @_;
	$value //= '';
	# No paths, quoting characters, HTTP control characters or filesystem
	# reserved characters. Keep printable Unicode station names.
	$value =~ s/[\p{C}\\\/:*?"<>|]+/ /g;
	$value =~ s/\s+/ /g;
	$value =~ s/^[ .]+|[ .]+$//g;
	while (length(encode_utf8($value)) > $max_bytes) {
		chop $value;
	}
	$value =~ s/[ .]+$//;
	return length($value) ? $value : 'Unbekannt';
}

sub _disposition {
	my ($journey, $date) = @_;
	my $train = train_label($journey);
	my $filename = join(' - ', _filename_part($train, 40),
		_filename_part($journey->{from_name}, 80),
		_filename_part($journey->{to_name}, 80), $date) . '.gpx';
	return _attachment_disposition($filename);
}

sub _attachment_disposition {
	my ($filename) = @_;
	my $ascii = NFKD($filename);
	$ascii =~ s/\p{M}//g;
	$ascii =~ s/[^ -~]/_/g;
	# Compatibility normalization can introduce ASCII quotes or slashes.
	$ascii =~ s/[\\\/:*?"<>|]+/ /g;
	$ascii =~ s/ +/ /g;
	my $encoded = encode_utf8($filename);
	$encoded =~ s/([^A-Za-z0-9._~-])/sprintf('%%%02X', ord($1))/ge;
	return qq{attachment; filename="$ascii"; filename*=UTF-8''$encoded};
}

sub prepare_gpx {
	my ($journey) = @_;
	return (undef, 'Cancelled journeys cannot be exported as a timed track.')
		if $journey->{cancelled};
	my ($departure, $arrival, $prefix) = journey_time_pair($journey);
	my $date = defined $prefix && ($prefix eq 'rt' ? $journey->{rt_departure} : $journey->{sched_departure});
	return (undef, 'GPX export requires valid departure and arrival times.')
		unless defined $departure && $date;
	# The stored timestamps are whole seconds; keep the GPX allocation
	# integral even for legacy fractional values.
	($departure, $arrival) = (int($departure), int($arrival));
	return (undef, 'GPX export requires valid departure and arrival times.') unless $arrival > $departure;

	my ($start, $end) = @{$journey}{qw(route_dep_index route_arr_index)};
	my $route = $journey->{route} // [];
	return (undef, 'GPX export cannot identify the travelled section.')
		unless defined $start && defined $end && $start >= 0
			&& $end > $start && $end <= $#$route;

	my $polyline;
	my $description = 'Point times are estimated by distance between known time anchors; not GPS measurements.';
	$description .= ' Time basis: ' . journey_duration($journey)->{basis} . '.';
	return (undef, 'GPX export encountered invalid track geometry.')
		if defined $journey->{polyline} && ref $journey->{polyline} ne 'ARRAY';
	if (@{$journey->{polyline} // []}) {
		return (undef, 'GPX export encountered invalid track geometry.')
			if grep { ref $_ ne 'ARRAY' } @{$journey->{polyline}};
		$polyline = _section($journey, $start, $end);
		return (undef, 'GPX export cannot identify the travelled section of the stored track.')
			unless $polyline;
	}
	else {
		# Preserve the existing station-only fallback, but do not describe
		# it as a reconstructed railway track.
		$polyline = [map { [$_->[2]{lon}, $_->[2]{lat}, $_->[1]] }
			@$route[$start .. $end]];
		$description .= ' Geometry connects station coordinates only; railway track is unavailable.';
	}
	return (undef, 'GPX export requires at least two valid track points.')
		if @$polyline < 2 || grep { !_valid_coordinate($_) } @$polyline;

	my $original_count = scalar @$polyline;
	my $original_distance = _cumulative_distances($polyline)->[-1];
	return (undef, 'GPX export requires a nonzero travel distance.') unless $original_distance > 0;

	# Only simplify the exported geometry; the saved polyline and route
	# remain untouched. Recalculate travel times on the simplified line.
	$polyline = _thin($polyline);
	my $distance = _cumulative_distances($polyline);
	return (undef, 'GPX export requires a nonzero travel distance.') unless $distance->[-1] > 0;
	$description .= sprintf(
		' RDP tolerance %d m: %d -> %d points; length %.3f -> %.3f km (change %+.3f%%).',
		RDP_TOLERANCE_M, $original_count, scalar @$polyline,
		$original_distance * EARTH_RADIUS_M / 1000,
		$distance->[-1] * EARTH_RADIUS_M / 1000,
		100 * ($distance->[-1] / $original_distance - 1),
	);

	my $duration = $arrival - $departure;
	# Dawarich stores time in seconds. If even the simplified geometry
	# cannot fit, do not silently remove station points or breach the
	# requested spatial tolerance merely to assign unique seconds.
	return (undef, 'GPX export: too many track points for the journey duration after 10 m thinning; check departure and arrival times.')
		if @$polyline > $duration + 1;

	# A timetable-only journey with copied actual endpoints still has
	# planned stop times; use them when the endpoint pair agrees.
	my $anchor_prefix = journey_duration($journey)->{basis} eq 'timetable'
		&& ($journey->{sched_dep_ts} // 0) == $departure
		&& ($journey->{sched_arr_ts} // 0) == $arrival ? 'sched' : $prefix;
	my ($anchors, $omitted) = _time_anchors(
		[@$route[$start .. $end]], $polyline, $anchor_prefix, $departure, $arrival);
	$description .= sprintf(' Intermediate time anchors: %d; unusable timed stops: %d.',
		@$anchors - 2, $omitted);
	my $points = _timed_points($polyline, $distance, $anchors);

	my $name = sprintf('%s: %s → %s', train_label($journey),
		map { $_ // '' } @{$journey}{qw(from_name to_name)});
	$name =~ s/[\x00-\x08\x0B\x0C\x0E-\x1F]//g;
	return ({
		name => $name, description => $description, polyline => $points,
		disposition => _disposition($journey, $date->strftime('%d.%m.%Y')),
	}, undef);
}

# Reuse the individual export, including its time and geometry validation.
# Separate tracks preserve the transfer gaps and the individual train names.
sub prepare_daily_gpx {
	my ($journeys, $day) = @_;
	my @tracks;
	for my $journey (@$journeys) {
		next if $journey->{cancelled};
		my ($track, $error) = prepare_gpx($journey);
		# Do not silently omit a journey if its geometry or times are invalid.
		return (undef, sprintf('Fahrt #%d (%s - %s): %s',
			$journey->{id} // 0, $journey->{from_name} // '',
			$journey->{to_name} // '', $error)) unless $track;
		push @tracks, $track;
	}
	return (undef, 'Keine exportierbaren Fahrten an diesem Tag.') unless @tracks;

	# UTC ISO-8601 timestamps sort chronologically, including during DST
	# transitions. Stable sorting retains journey-ID order for identical starts.
	@tracks = sort { $a->{polyline}[0][3] cmp $b->{polyline}[0][3] } @tracks;
	return ({
		tracks => \@tracks,
		disposition => _attachment_disposition('Fahrten - ' . $day->strftime('%d.%m.%Y') . '.gpx'),
	}, undef);
}

1;
