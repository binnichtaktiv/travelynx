package Travelynx::Helper::WagonFormation;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(formation_display);

# Use the platform direction when known; otherwise show a schematic train.
# Reversing must change both group order and the order inside each group.
sub formation_display {
	my ($formation, $platform_direction) = @_;
	my $raw_direction = $formation->direction;
	my $known_platform = defined $platform_direction
	  && ($platform_direction eq 'l' || $platform_direction eq 'r');
	my $reverse = $known_platform
	  && ($platform_direction eq 'l' ? 0 : 100) != $raw_direction;
	my $direction = $known_platform ? $platform_direction
	  : $raw_direction == 100 ? 'r' : 'l';

	my @groups;
	for my $group ($reverse ? reverse $formation->groups : $formation->groups) {
		my @carriages;
		for my $wagon ($reverse ? reverse $group->carriages : $group->carriages) {
			next if $wagon->is_locomotive || $wagon->is_powercar;
			my $kind = $wagon->is_closed ? 'closed'
			  : $wagon->has_first_class && $wagon->has_second_class ? 'mixed'
			  : $wagon->has_first_class ? 'first'
			  : $wagon->has_second_class ? 'second' : 'other';
			push @carriages, {
				kind   => $kind,
				number => $wagon->number,
				type   => $wagon->type,
			};
		}
		push @groups, \@carriages if @carriages;
	}
	return {
		direction      => $direction,
		known_platform => $known_platform,
		groups         => \@groups,
	};
}

1;
