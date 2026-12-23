package Travelynx::Helper::JourneyDetails;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;
use Exporter 'import';

our @EXPORT_OK = qw(journey_time_pair journey_duration format_duration journey_timing has_time_comparison journey_share_text);

# Epoch zero is the existing missing-time sentinel; negative epochs are
# legitimate historical dates. Do not invent a duration from one endpoint.
sub _elapsed {
	my ($departure, $arrival) = @_;
	return undef unless defined $departure && defined $arrival
	  && $departure != 0 && $arrival != 0 && $arrival > $departure;
	return $arrival - $departure;
}

# Prefer a complete recorded pair; otherwise use a complete planned pair.
# Never mix endpoints from different time bases. Cancelled rides have no
# actual travel interval. GPX, durations and transfer statistics share this.
sub journey_time_pair {
	my ($journey) = @_;
	for my $prefix ($journey->{cancelled} ? ('sched') : qw(rt sched)) {
		my ($dep, $arr) = @{$journey}{"${prefix}_dep_ts", "${prefix}_arr_ts"};
		return ($dep, $arr, $prefix) if defined _elapsed($dep, $arr);
	}
	return;
}

# Durations are elapsed time, not a local clock subtraction (DST changes
# and overnight trips therefore work without any special casing).
sub journey_duration {
	my ($journey) = @_;
	my $quality = ($journey->{user_data} // {})->{time_quality} // '';
	my ($dep, $arr, $prefix) = journey_time_pair($journey);
	return {seconds => undef, basis => 'unknown', planned => undef} unless defined $prefix;
	my $seconds = $arr - $dep;
	my ($basis, $comparison);
	if ($journey->{cancelled}) {
		$basis = $quality eq 'estimated' ? 'estimated-plan' : 'planned';
	}
	elsif ($quality eq 'timetable' && ($prefix eq 'sched'
		|| (($journey->{sched_dep_ts} // 0) == $dep && ($journey->{sched_arr_ts} // 0) == $arr))) {
		$basis = 'timetable';
	}
	elsif ($prefix eq 'rt') {
		# Retain independently edited times without claiming that a
		# timetable-only or estimated entry is confirmed actual history.
		$basis = $quality eq 'estimated' ? 'estimated'
		  : $quality eq 'actual' ? 'actual' : 'recorded';
		my $planned = _elapsed(@{$journey}{qw(sched_dep_ts sched_arr_ts)});
		$comparison = $planned if defined $planned && $planned != $seconds;
	}
	else {
		$basis = $quality eq 'estimated' ? 'estimated-plan' : 'planned';
	}
	return {seconds => $seconds, basis => $basis, planned => $comparison};
}

# Accept real JSON booleans and the text representation returned by SQL.
# In particular, the string "false" is truthy in Perl but is not evidence.
sub has_time_comparison {
	my ($flag) = @_;
	return defined $flag && ($flag eq '1' || $flag eq 'true');
}

# Use the same duration as the details page. A copied timetable or estimated
# timestamp cannot establish that the real train ran on time. Legacy entries
# without a quality label retain the recorded-time interpretation.
sub journey_timing {
	my ($journey) = @_;
	my $duration = journey_duration($journey);
	my $data = $journey->{user_data} // {};
	my $quality = $data->{time_quality} // '';
	my $scheduled = _elapsed(@{$journey}{qw(sched_dep_ts sched_arr_ts)});
	my ($dep_delay, $arr_delay);
	if (!$journey->{cancelled} && $quality ne 'timetable' && $quality ne 'estimated') {
		for my $which (qw(dep arr)) {
			my ($plan, $real) = @{$journey}{"sched_${which}_ts", "rt_${which}_ts"};
			next unless $plan && $real;
			# For manual actual-only quick entries, identical copied values
			# are ambiguous unless both inputs were supplied independently.
			my $comparison = ($data->{time_comparison} // {})->{$which} // 0;
			next if $journey->{is_manual} && $quality eq 'actual' && $plan == $real
			  && !has_time_comparison($comparison);
			my $minutes = ($real - $plan) / 60;
			if ($which eq 'dep') { $dep_delay = $minutes; }
			else { $arr_delay = $minutes; }
		}
	}
	my ($dep, $arr) = journey_time_pair($journey);
	return {
		departure => $dep,
		arrival => $arr,
		duration => $duration->{seconds},
		scheduled => $scheduled,
		approximate => $quality eq 'timetable' || $quality eq 'estimated'
		  || $duration->{basis} eq 'planned' || $duration->{basis} eq 'estimated-plan' ? 1 : 0,
		delay_dep => $dep_delay,
		delay_arr => $arr_delay,
	};
}

# Use the same evidence for the private share button and public link preview.
sub journey_share_text {
	my ($journey, $english) = @_;
	my $timing = journey_timing($journey);
	my $delay = '';
	if (defined $timing->{delay_arr}) {
		$delay = !$timing->{delay_arr} ? ($english ? 'on time ' : 'pünktlich ')
		  : int($timing->{delay_arr}) ? sprintf($english ? '%+d min ' : 'mit %+d ', $timing->{delay_arr}) : '';
	}
	my $text = $journey->{km_route}
	  ? sprintf('%.0f km', $journey->{km_route}) : ($english ? 'Journey' : 'Fahrt');
	$text .= sprintf($english ? ' on %s %s' : ' mit %s %s', $journey->{type} // '', $journey->{no} // '');
	my $arrival = $journey->{rt_arr_ts} ? $journey->{rt_arrival}
	  : $journey->{sched_arr_ts} ? $journey->{sched_arrival} : undef;
	$text .= sprintf($english ? ' – Arrival %sat %s' : ' – Ankunft %sum %s', $delay, $arrival->strftime('%H:%M')) if $arrival;
	return $text;
}

# Compact SI-style units; keep the total hours rather than wrapping at 24 h.
sub format_duration {
	my ($seconds) = @_;
	return '' unless defined $seconds && $seconds > 0;
	my ($hours, $minutes, $remainder) = (int($seconds / 3600), int($seconds / 60) % 60, $seconds % 60);
	my @parts;
	push @parts, "$hours h" if $hours;
	push @parts, $hours ? sprintf('%02d min', $minutes) : "$minutes min" if $hours || $minutes;
	push @parts, "$remainder s" if $remainder;
	return join ' ', @parts;
}

1;
