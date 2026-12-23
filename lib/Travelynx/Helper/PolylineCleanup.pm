package Travelynx::Helper::PolylineCleanup;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(polyline_report prune_unused_osm);

# Both tables reference the same shared geometry table. Include all journeys,
# including cancelled ones. NOT EXISTS also handles NULL polyline IDs.
my $unreferenced = q{
	not exists (select 1 from journeys j where j.polyline_id = p.id)
	and not exists (select 1 from in_transit t where t.polyline_id = p.id)
};

sub _report_sql {
	return qq{
		select p.source, count(*) as total,
			count(*) filter (where $unreferenced) as unused
		from polylines p
		group by p.source order by p.source
	};
}

sub _prune_sql {
	# Recompute the predicate, never delete IDs saved from an earlier report.
	# GPX and backend geometry are intentionally excluded.
	return qq{
		delete from polylines as p
		where p.source = 'osm' and $unreferenced
	};
}

sub polyline_report {
	my ($db) = @_;
	return $db->query(_report_sql())->hashes->to_array;
}

# Call only with all application/worker processes stopped. Some existing
# writers look up or insert a polyline and attach it in separate statements.
# Table locks protect this transaction, but cannot protect a writer holding
# an unattached ID outside a transaction. See doc/polyline-cleanup.md.
sub prune_unused_osm {
	my ($db) = @_;
	my $tx = $db->begin;
	$db->query(q{set local lock_timeout = '2s'});
	$db->query(q{
		lock table journeys, in_transit, polylines
		in share row exclusive mode nowait
	});
	my $deleted = $db->query(_prune_sql())->rows;
	$tx->commit;
	return 0 + $deleted;
}

1;
