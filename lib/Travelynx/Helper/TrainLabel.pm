package Travelynx::Helper::TrainLabel;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';
our @EXPORT_OK = qw(train_label);

# The public line designation (e.g. RE3) may differ completely from
# the operating train type/number (e.g. NX 12345). Do not combine them.
# Long-distance trains are normally identified by their train number,
# not a timetable line number such as ICE line 10.
sub train_label {
	my ($journey) = @_;
	my ($type, $line, $number) = map {
		my $value = $_ // '';
		$value =~ s/\s+/ /g;
		$value =~ s/^ | $//g;
		$value
	} @{$journey}{qw(type line no)};
	my $long_distance = $type =~ /\A(?:ICE|IC|EC|ECE|EN|NJ|RJX?|TGV)\z/i;

	if (length($line) && !($long_distance && length($number))) {
		if ($line =~ /\A[0-9]/) {
			# Some backends only store the numeric line suffix. Use a
			# known public category, but never guess RE/RB from an operator.
			return "$type $line" if $type =~ /\A(?:RE|RB|IRE|S|S-Bahn|U|U-Bahn|R|IR)\z/i;
			return "Linie $line";
		}
		$line =~ s/\A([\p{L}-]+)(?=[0-9])/$1 /;
		return $line;
	}
	# A missing public line cannot be reconstructed from the train number.
	# Avoid repeating the type if a backend already includes it in no.
	$number =~ s/\A\Q$type\E\s*(?=[0-9])//i if length $type;
	return join ' ', grep { length $_ } ($type, $number);
}

1;
