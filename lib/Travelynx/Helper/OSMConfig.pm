package Travelynx::Helper::OSMConfig;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(rail_db_path parallelism timeout_seconds nightly_enabled graph_generation);

sub rail_db_path {
	return $ENV{TRAVELYNX_OSM_RAIL_DB} || '/var/lib/travelynx/osm/rail.sqlite';
}

sub graph_generation {
	my ($path) = @_;
	my @st = stat($path // rail_db_path());
	return @st ? join(':', @st[0,1,7,9,10]) : 'unavailable';
}

sub parallelism {
	my $value = $ENV{TRAVELYNX_OSM_PARALLEL} // 2;
	die 'TRAVELYNX_OSM_PARALLEL must be 1, 2 or 3'
	  unless $value =~ /\A[123]\z/;
	return 0 + $value;
}

# Enable nightly reconstruction by default. Set to 0 on the OSM worker
# to keep only explicitly requested jobs.
sub nightly_enabled {
	return ($ENV{TRAVELYNX_OSM_NIGHTLY} // '1') ne '0';
}

sub timeout_seconds {
	my $value = $ENV{TRAVELYNX_OSM_TIMEOUT} // 600;
	die 'TRAVELYNX_OSM_TIMEOUT must be 1..3600 seconds'
	  unless $value =~ /\A[0-9]{1,4}\z/ && $value >= 1 && $value <= 3600;
	return 0 + $value;
}

1;
