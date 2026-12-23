package Travelynx::Helper::GPXImport;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;
use Exporter 'import';
use Encode qw(encode decode FB_CROAK LEAVE_SRC);
use Scalar::Util qw(looks_like_number);

our @EXPORT_OK = qw(parse_gpx match_gpx_stops valid_lonlat resolve_gpx_scope);

use constant MAX_POINTS => 200_000;
use constant MAX_STOP_DISTANCE => 1_500;
# Bound both CPU work and the memory used for the ordered matching.
use constant MAX_COMPARISONS => 3_000_000;
use constant MAX_CANDIDATES => 200_000;
my $rad = atan2(0, -1) / 180;
my $meters = 6_371_000 * $rad;

# Accept the radio group or the legacy submit buttons, never both.
sub resolve_gpx_scope {
	my ($scopes, $legacy_full, $legacy_partial) = @_;
	if (@$scopes) {
		return undef if @$scopes != 1 || !defined $scopes->[0] || $legacy_full || $legacy_partial;
		return $scopes->[0] =~ /\A(?:full|partial)\z/ ? $scopes->[0] : undef;
	}
	return undef if ($legacy_full && $legacy_partial) || (!$legacy_full && !$legacy_partial);
	return $legacy_full ? 'full' : 'partial';
}

sub valid_lonlat {
	my ($lon, $lat) = @_;
	return defined $lon && defined $lat && !ref $lon && !ref $lat
		&& looks_like_number($lon) && looks_like_number($lat)
		&& $lon >= -180 && $lon <= 180 && $lat >= -90 && $lat <= 90;
}

sub parse_gpx {
	my ($xml) = @_;
	# The parser must never see a DTD, including its internal subset
	# (libxml2 CVE-2026-6653). Validate UTF-8 before searching for markup
	# so alternate encodings cannot hide it. GPX exports use UTF-8.
	my $bytes = eval { utf8::is_utf8($xml) ? encode('UTF-8', $xml, FB_CROAK) : $xml };
	return (undef, 'Ungültige GPX-Datei (UTF-8 erforderlich).') unless defined $bytes;
	return (undef, 'GPX-Datei ist größer als 10 MiB.')
		if length($bytes) > 10 * 1024 * 1024;
	my $text = eval { decode('UTF-8', $bytes, FB_CROAK | LEAVE_SRC) };
	return (undef, 'Ungültige GPX-Datei (UTF-8 erforderlich).')
		if !defined $text || index($text, "\0") >= 0;
	if ($text =~ /\A\x{FEFF}?<\?xml(?=[ \t\r\n])/) {
		return (undef, 'Ungültige GPX-Datei (XML-Deklaration).')
			unless $text =~ /\A\x{FEFF}?<\?xml([ \t\r\n][^?]*)\?>/s;
		my $decl = $1;
		return (undef, 'Ungültige GPX-Datei (UTF-8 erforderlich).')
			if $decl =~ /\bencoding\s*=\s*(['"])([^'"]*)\1/
				&& $2 !~ /\A(?:UTF-8|US-ASCII)\z/i;
	}
	return (undef, 'GPX-Dateien mit DTD werden nicht unterstützt.')
		if index($text, '<!DOCTYPE') >= 0;
	require XML::LibXML;
	my $doc = eval {
		my $d = XML::LibXML->load_xml(
			string => $bytes, no_network => 1, load_ext_dtd => 0, expand_entities => 0);
		die 'DTD not permitted' if $d->internalSubset || $d->externalSubset;
		$d;
	};
	return (undef, 'Ungültige GPX-Datei (XML).') unless $doc;
	my $root = $doc->documentElement;
	my $ns = $root->namespaceURI // '';
	return (undef, 'Nur GPX 1.0 und 1.1 mit Trackpunkten werden unterstützt.')
		unless $root->localname eq 'gpx'
			&& ($ns eq 'http://www.topografix.com/GPX/1/1' || $ns eq 'http://www.topografix.com/GPX/1/0');

	my $ctx = XML::LibXML::XPathContext->new($doc);
	$ctx->registerNs('gpx', $ns);
	my @segments = $ctx->findnodes('/gpx:gpx/gpx:trk/gpx:trkseg[gpx:trkpt]');
	# Persisted geometry has no representation for discontinuities. Do not
	# invent a straight connection between unrelated rides or track segments.
	return (undef, 'Die Datei enthält mehrere Tracks oder Tracksegmente. Bitte lade nur einen durchgehenden Track für diese Fahrt hoch.')
		if @segments > 1;
	return (undef, 'Die GPX-Datei enthält keine Trackpunkte.') unless @segments;
	my @points;
	for my $point ($ctx->findnodes('gpx:trkpt', $segments[0])) {
		my ($lon, $lat) = map { $point->getAttribute($_) } qw(lon lat);
		return (undef, 'Ungültige GPX-Koordinaten oder mehr als 200.000 Trackpunkte.')
			unless valid_lonlat($lon, $lat) && @points < MAX_POINTS;
		push @points, [0 + $lon, 0 + $lat];
	}
	return (undef, 'Die GPX-Datei benötigt mindestens zwei Trackpunkte.') if @points < 2;
	return (\@points, undef);
}

sub _wrap {
	my ($delta) = @_;
	$delta -= 360 if $delta > 180;
	$delta += 360 if $delta < -180;
	return $delta;
}

# Closest point on a track segment in a local metre projection centred
# on the station. A simplified GPX need not have a vertex at every station.
# Return the fraction along the segment and squared distance.
sub _projection {
	my ($a, $b, $lon, $lat, $scale) = @_;
	my $x = _wrap($a->[0] - $lon) * $scale;
	my $y = ($a->[1] - $lat) * $meters;
	my $dx = _wrap($b->[0] - $a->[0]) * $scale;
	my $dy = ($b->[1] - $a->[1]) * $meters;
	my $length = $dx*$dx + $dy*$dy;
	my $t = $length ? -($x*$dx + $y*$dy) / $length : 0;
	$t = 0 if $t < 0;
	$t = 1 if $t > 1;
	return ($t, ($x+$t*$dx)**2 + ($y+$t*$dy)**2);
}

sub _point_distance {
	my ($point, $lon, $lat, $scale) = @_;
	return (_wrap($point->[0] - $lon)*$scale)**2 + (($point->[1]-$lat)*$meters)**2;
}

# Find an ordered, minimum-cost sequence of station projections. The
# cumulative squared distances prefer close matches while the strict
# position order prevents collisions and handles repeated stops/loops.
# The original points are kept; projected markers are inserted as needed.
sub match_gpx_stops {
	my ($raw, $route) = @_;
	return (undef, 'Die Fahrt benötigt mindestens zwei bekannte Halte.')
		if ref $route ne 'ARRAY' || @$route < 2;
	return (undef, 'Ungültige GPX-Koordinaten.')
		if ref $raw ne 'ARRAY' || @$raw > MAX_POINTS
			|| grep { ref $_ ne 'ARRAY' || !valid_lonlat(@$_[0,1]) } @$raw;
	my @points;
	for my $p (@$raw) {
		next if @points && $p->[0] == $points[-1][0] && $p->[1] == $points[-1][1];
		push @points, [@$p[0,1]];
	}
	return (undef, 'Die GPX-Datei enthält keine Strecke.') if @points < 2;
	return (undef, 'Track oder Halteliste zu groß. Bitte vereinfache die GPX-Datei.')
		if (@$route - 2) * (@points - 1) > MAX_COMPARISONS;

	my @previous;
	my $candidate_count = 0;
	my $max_distance2 = MAX_STOP_DISTANCE ** 2;
	for my $i (0 .. $#$route) {
		my $stop = $route->[$i];
		return (undef, 'Mindestens ein Halt hat keine Stations-ID oder Koordinaten.')
			if ref $stop ne 'ARRAY' || !defined $stop->[1] || !$stop->[1]
				|| ref $stop->[2] ne 'HASH' || !valid_lonlat(@{$stop->[2]}{qw(lon lat)});
		my ($lon, $lat) = @{$stop->[2]}{qw(lon lat)};
		my $scale = $meters * cos($lat * $rad);
		my @next;

		if ($i == 0 || $i == $#$route) {
			my $pos = $i == 0 ? 0 : $#points;
			my $cost = _point_distance($points[$pos], $lon, $lat, $scale);
			if ($cost <= $max_distance2) {
				if (!$i) {
					push @next, [$pos, $cost, undef];
				}
				else {
					my $best;
					for my $prev (@previous) {
						next if $prev->[0] >= $pos;
						$best = $prev if !$best || $prev->[1] < $best->[1];
					}
					push @next, [$pos, $cost + $best->[1], $best] if $best;
				}
			}
		}
		else {
			my ($j, $best) = (0, undef);
			for my $s (0 .. $#points - 1) {
				my ($t, $cost) = _projection($points[$s], $points[$s+1], $lon, $lat, $scale);
				next if $cost > $max_distance2;
				my $pos = $s + $t;
				# Adjacent segments can project to the same vertex.
				next if @next && $next[-1][0] == $pos;
				while ($j < @previous && $previous[$j][0] < $pos) {
					$best = $previous[$j] if !$best || $previous[$j][1] < $best->[1];
					$j++;
				}
				next unless $best;
				return (undef, 'Zu viele mögliche Haltezuordnungen. Bitte vereinfache die GPX-Datei.')
					if ++$candidate_count > MAX_CANDIDATES;
				push @next, [$pos, $cost + $best->[1], $best];
			}
		}
		return (undef, "Der Track passt nicht zur Halteliste: $stop->[0] konnte in Fahrtrichtung nicht innerhalb von 1,5 km zugeordnet werden.")
			if !@next;
		@previous = @next;
	}

	my @positions;
	for (my $node = $previous[0]; $node; $node = $node->[2]) {
		push @positions, $node->[0];
	}
	@positions = reverse @positions;
	my @polyline;
	my $i = 0;
	for my $vertex (0 .. $#points) {
		push @polyline, $points[$vertex];
		if ($i <= $#$route && $positions[$i] == $vertex) {
			$polyline[-1][2] = $route->[$i++][1];
		}
		while ($i <= $#$route && $positions[$i] < $vertex + 1) {
			my $t = $positions[$i] - $vertex;
			my ($a, $b) = @points[$vertex, $vertex+1];
			push @polyline, [_wrap($a->[0] + $t * _wrap($b->[0]-$a->[0])),
				$a->[1] + $t * ($b->[1]-$a->[1]), $route->[$i++][1]];
		}
	}
	return (\@polyline, undef);
}

1;
