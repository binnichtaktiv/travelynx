package Travelynx::Helper::OSMFailure;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;
use Exporter 'import';
our @EXPORT_OK = qw(journey_failure);

# Convert known router/validation failures into bounded user-facing data.
# Unknown exceptions remain in the worker log (paths, SQL, stderr, etc.
# must not be copied into every job or shown to the user).
sub journey_failure {
	my ($id, $reason, $route) = @_;
	$reason //= '';
	my $failure = { journey_id => 0 + $id, reason => 'Routenberechnung fehlgeschlagen' };

	if ($reason =~ /\AKeine plausible Bahnverbindung/) {
		$failure->{reason} = 'Keine passende Bahnverbindung gefunden';
		# Router reports 1-based positions in the full route, not in the
		# ridden section. A repeated station still refers to its exact occurrence.
		if ($reason =~ /zwischen Halt ([0-9]+) und Halt ([0-9]+) gefunden/) {
			my ($from, $to) = ($1, $2);
			if (ref $route eq 'ARRAY' && $from >= 1 && $to == $from + 1
				&& $to <= @$route && ref $route->[$from-1] eq 'ARRAY'
				&& ref $route->[$to-1] eq 'ARRAY'
				&& length($route->[$from-1][0] // '') && length($route->[$to-1][0] // '')) {
				$failure->{segment} = [
					substr($route->[$from-1][0], 0, 200),
					substr($route->[$to-1][0], 0, 200)
				];
			}
		}
	}
	elsif ($reason =~ /\AOSM-Router Zeitlimit erreicht(?:: ([0-9]+)s)?\z/) {
		my $seconds = $1;
		$failure->{reason} = 'Zeitlimit erreicht';
		if (defined $seconds && $seconds > 0) {
			my $duration = $seconds % 60 == 0 ? ($seconds / 60) . ' Minuten' : "$seconds Sekunden";
			$failure->{detail} = "Berechnung nach $duration abgebrochen.";
		}
	}
	elsif ($reason =~ /\A(?:Vorhandene Strecke passt nicht zur Fahrt|Kein Schienenverkehr|Fahrt enthält weniger als zwei Halte|Start\/Ziel nicht in Route gefunden|Mindestens ein Halt hat keine Koordinaten|Mindestens ein Halt liegt nicht nahe genug an einem verwendbaren OSM-Bahnknoten|Fahrt wurde gelöscht|Fahrt wurde zwischenzeitlich geändert|Ungültige Router-Koordinaten|Ungültige Haltezuordnung|Die zusammenhängende Route konnte nicht rekonstruiert werden|OSM-Router Prozessfehler)\z/) {
		$failure->{reason} = $reason;
	}
	else {
		$failure->{detail} = 'Weitere Informationen stehen im Serverprotokoll.';
	}
	return $failure;
}

1;
