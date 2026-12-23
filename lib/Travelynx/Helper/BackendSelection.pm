package Travelynx::Helper::BackendSelection;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(backend_selection);

# Show each selectable backend once. Keep experimental services in their
# own group even when they are frequently used or match the last destination.
sub backend_selection {
	my (%opt) = @_;
	my %frequent = map { $_ => 1 } @{ $opt{frequent} // [] };
	my %suggested = map { $_ => 1 } @{ $opt{suggested} // [] };
	my %groups = map { $_ => [] }
		qw(recommended frequent suggested association other experimental);
	my %seen;
	my $active;
	for my $backend (sort {
		lc($a->{name} // '') cmp lc($b->{name} // '') || $a->{id} <=> $b->{id}
	} @{ $opt{backends} }) {
		my $id = $backend->{id};
		next if $seen{$id}++;
		if (defined $opt{active_id} && $id == $opt{active_id}) {
			$active = $backend;
			next;
		}
		next unless $backend->{type};
		my $group = $backend->{experimental} || $backend->{legacy} ? 'experimental'
			: $backend->{recommended} ? 'recommended'
			: $frequent{$id} ? 'frequent'
			: $suggested{$id} ? 'suggested'
			: $backend->{association} ? 'association'
			: 'other';
		push @{ $groups{$group} }, $backend;
	}
	return {
		active => $active,
		groups => [
			map { +{ id => $_, backends => $groups{$_} } }
			grep { @{ $groups{$_} } }
			qw(recommended frequent suggested association other experimental)
		],
	};
}

1;
