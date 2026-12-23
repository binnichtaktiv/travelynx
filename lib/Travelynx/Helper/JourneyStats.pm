package Travelynx::Helper::JourneyStats;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';
use Travelynx::Helper::JourneyDetails qw(journey_timing);

our @EXPORT_OK = qw(summarize_journeys);

# The caller supplies the journeys in the selected calendar period and
# a timezone-specific formatter for overlapping journey diagnostics.
sub summarize_journeys {
	my ( $format_epoch, @journeys ) = @_;
	my $km_route         = 0;
	my $km_beeline       = 0;
	my $min_travel_sched = 0;
	my $min_travel_real  = 0;
	my $delay_dep        = 0;
	my $delay_arr        = 0;
	my $interchange_real = 0;
	my $num_trains       = 0;
	my $num_journeys     = 0;
	my ($num_duration_known, $num_timing_approx, $num_delay_dep, $num_delay_arr,
	    $num_delay_both, $num_punctual, $num_hour_delay, $timed_km,
	    $num_distance_known, $min_timed_distance) = (0) x 10;
	my @inconsistencies;

	my @intervals;
	for my $journey (@journeys) {
		next if $journey->{cancelled};
		$num_trains++;
		$km_route   += $journey->{km_route}   // 0;
		$km_beeline += $journey->{km_beeline} // 0;
		$num_distance_known++ if defined $journey->{km_route};
		my $timing = journey_timing($journey);
		# A journey with no complete pair still belongs between adjacent
		# rides if its departure is known. Do not infer a transfer across it.
		push @intervals, [$journey, $timing,
			$timing->{departure} // ($journey->{rt_dep_ts} || $journey->{sched_dep_ts} || 0)];
		if (defined $timing->{scheduled}) {
			$min_travel_sched += $timing->{scheduled} / 60;
		}
		if (defined $timing->{duration}) {
			$min_travel_real += $timing->{duration} / 60;
			$num_duration_known++;
			$num_timing_approx++ if $timing->{approximate};
			if (defined $journey->{km_route}) {
				$timed_km += $journey->{km_route};
				$min_timed_distance += $timing->{duration} / 60;
			}
		}
		if (defined $timing->{delay_dep}) {
			$delay_dep += $timing->{delay_dep};
			$num_delay_dep++;
		}
		if (defined $timing->{delay_arr}) {
			$delay_arr += $timing->{delay_arr};
			$num_delay_arr++;
			$num_hour_delay++ if $timing->{delay_arr} >= 60;
		}
		if (defined $timing->{delay_dep} && defined $timing->{delay_arr}) {
			$num_delay_both++;
			$num_punctual++ if !$timing->{delay_dep} && !$timing->{delay_arr};
		}
	}

	# Sort the effective time intervals (not the raw recorded departures,
	# which may disagree with the complete planned fallback). Track the
	# furthest arrival: a short ride nested inside a long one cannot turn
	# the time until a third ride into a fictitious transfer.
	my ($previous, $furthest_arrival, $unknown_between);
	for my $entry (sort { $a->[2] <=> $b->[2] || ($a->[0]{id} // 0) <=> ($b->[0]{id} // 0) } @intervals) {
		my ($journey, $timing) = @$entry;
		if (!defined $timing->{duration}) {
			$num_journeys++;
			$unknown_between = 1;
			next;
		}
		my ($dep, $arr) = @{$timing}{qw(departure arrival)};
		if (defined $furthest_arrival && $dep < $furthest_arrival) {
			push @inconsistencies, {
				conflict => {
					train => _train_label($previous),
					arr => $format_epoch->($furthest_arrival),
					id => $previous->{id},
				},
				ignored => {
					train => _train_label($journey),
					dep => $format_epoch->($dep),
					id => $journey->{id},
				},
			};
		}
		elsif (defined $furthest_arrival && !$unknown_between && $dep - $furthest_arrival < 3600) {
			$interchange_real += ($dep - $furthest_arrival) / 60;
		}
		else {
			$num_journeys++;
		}
		if (!defined $furthest_arrival || $arr > $furthest_arrival) {
			($previous, $furthest_arrival) = ($journey, $arr);
		}
		$unknown_between = 0;
	}

	my $ret = {
		km_route             => $km_route,
		km_beeline           => $km_beeline,
		num_trains           => $num_trains,
		num_journeys         => $num_journeys,
		num_duration_known   => $num_duration_known,
		num_timing_approx    => $num_timing_approx,
		num_delay_dep        => $num_delay_dep,
		num_delay_arr        => $num_delay_arr,
		num_delay_both       => $num_delay_both,
		num_punctual         => $num_punctual,
		num_hour_delay       => $num_hour_delay,
		timed_km             => $timed_km,
		num_distance_known   => $num_distance_known,
		min_timed_distance   => $min_timed_distance,
		min_travel_sched     => $min_travel_sched,
		min_travel_real      => $min_travel_real,
		min_interchange_real => $interchange_real,
		delay_dep            => $delay_dep,
		delay_arr            => $delay_arr,
		inconsistencies      => \@inconsistencies,
	};
	for my $key (
		qw(min_travel_sched min_travel_real min_interchange_real delay_dep delay_arr)
	  )
	{
		my $strf_key = $key . '_strf';
		my $value    = $ret->{$key};
		$ret->{$strf_key} = q{};
		if ( $ret->{$key} < 0 ) {
			$ret->{$strf_key} .= '-';
			$value *= -1;
		}
		$ret->{$strf_key} .= sprintf( '%02d:%02d', $value / 60, $value % 60 );
	}
	return $ret;
}

sub _train_label {
	my ($journey) = @_;
	return ($journey->{is_motis} ? '' : $journey->{type} // '') . ' '
		. ($journey->{line} // $journey->{no} // '');
}

1;
