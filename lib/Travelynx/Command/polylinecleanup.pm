package Travelynx::Command::polylinecleanup;

# SPDX-License-Identifier: AGPL-3.0-or-later
use Mojo::Base 'Mojolicious::Command';
use Travelynx::Helper::PolylineCleanup qw(polyline_report prune_unused_osm);

has description => 'Report unused route geometry; optionally prune unused OSM tracks offline';
has usage => sub { shift->extract_usage };

sub run {
	my ($self, $action, @args) = @_;
	$action //= 'check';

	if ($action eq 'check' and not @args) {
		my $rows = polyline_report($self->app->pg->db);
		printf "%-12s %10s %10s %10s\n", 'Source', 'Total', 'In use', 'Unused';
		for my $row (@$rows) {
			printf "%-12s %10d %10d %10d\n", $row->{source},
				$row->{total}, $row->{total} - $row->{unused}, $row->{unused};
		}
		print "No data changed. Only unused OSM tracks are eligible for pruning.\n";
	}
	elsif ($action eq 'prune' and @args == 1 and $args[0] eq '--offline') {
		my $count = prune_unused_osm($self->app->pg->db);
		print "Pruned $count unused OSM track(s).\n";
	}
	else {
		die "Usage: index.pl polylinecleanup [check | prune --offline]\n"
		  . "Pruning requires a backup and stopping all application and worker processes first.\n";
	}
}

1;

__END__

=head1 SYNOPSIS

  Usage: index.pl polylinecleanup [check | prune --offline]

  check (default) reports stored and unreferenced tracks by source, without
  changing any data.

  prune --offline deletes only unreferenced OSM tracks. Stop all application
  and worker processes and back up PostgreSQL before running this command.
  The flag is an operator acknowledgement, not automatic process detection.
