package Travelynx::Helper::JourneyRestore;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';
use Travelynx::Helper::GPXImport qw(valid_lonlat);
use Travelynx::Helper::OSMRoute qw(route_signature saved_corrections);

our @EXPORT_OK = qw(exported_journey restore_track_options restore_corrections);

# Normalize the historical export field names for the existing journey
# occurrence/signature helpers. No database IDs are copied into journeys.
sub exported_journey {
	my ($row) = @_;
	return {
		type => $row->{train_type}, backend_id => $row->{backend_id},
		from_eva => $row->{dep_eva}, to_eva => $row->{arr_eva},
		from_name => $row->{dep_name}, to_name => $row->{arr_name},
		sched_dep_ts => $row->{sched_dep_ts}, sched_arr_ts => $row->{sched_arr_ts},
		rt_dep_ts => $row->{real_dep_ts}, rt_arr_ts => $row->{real_arr_ts},
		route => $row->{route},
	};
}

# Validate backup geometry without simplifying it or inferring its origin.
# For older exports the source and polyline endpoints were not recorded.
# Keep the historical backend default rather than guessing OSM provenance.
sub restore_track_options {
	my ($row, $map_eva) = @_;
	my $polyline = $row->{polyline};
	return (undef, undef) if !defined $polyline;
	return (undef, 'Invalid polyline in export') unless ref $polyline eq 'ARRAY';
	return (undef, undef) if !@$polyline;
	return (undef, 'Invalid polyline in export')
		if grep {
			ref $_ ne 'ARRAY' || !valid_lonlat(@$_[0,1])
		} @$polyline;

	my $source = $row->{polyline_source} // 'backend';
	return (undef, 'Unknown polyline source in export')
		unless !ref $source && $source =~ /\A(?:backend|gpx|osm)\z/;
	my $metadata = $row->{polyline_source_metadata};
	return (undef, 'Invalid polyline source metadata in export')
		if defined $metadata && ref $metadata ne 'HASH';
	$map_eva //= sub { $_[0] };
	my @points;
	for my $point (@$polyline) {
		my @entry = @$point;
		$entry[2] = $map_eva->($entry[2]) if defined $entry[2];
		push @points, \@entry;
	}
	return ({
		polyline => \@points,
		source => $source,
		source_metadata => $metadata,
		from_eva => $map_eva->($row->{polyline_origin_eva} // $row->{dep_eva}),
		to_eva => $map_eva->($row->{polyline_destination_eva} // $row->{arr_eva}),
	}, undef);
}

# Correction signatures include backend and station IDs, which may change
# during migration. Rebind only corrections proven valid for the source
# journey; never turn stale constraints into valid ones.
sub restore_corrections {
	my ($track, $old, $old_start, $old_end, $fresh, $start, $end, $map_eva) = @_;
	return unless $track->{source} eq 'osm';
	my $constraints = saved_corrections($old, $track, $old_start, $old_end);
	return unless %$constraints;
	my $signature = route_signature($fresh, $start, $end);
	return unless defined $signature;
	$map_eva //= sub { $_[0] };
	my %remapped;
	for my $segment (keys %$constraints) {
		$remapped{$segment} = [map {
			[$_->[0], $map_eva->($_->[1]), $_->[2]]
		} @{$constraints->{$segment}}];
	}
	$track->{source_metadata} = {
		%{$track->{source_metadata}},
		correction => {
			%{$track->{source_metadata}{correction}},
			route_signature => $signature,
			constraints => \%remapped,
		},
	};
	return 1;
}

1;
