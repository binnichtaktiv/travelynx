package Travelynx::Helper::JourneyEdit;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';
use Travelynx::Helper::JourneyDetails qw(has_time_comparison);

our @EXPORT_OK = qw(route_indexes reconcile_route manual_time_edit shift_route_times);

# Exact timetable/actual matches take precedence over a timeless occurrence.
# A unique matching station remains identifiable even if its journey time was
# corrected after its backend stop record was saved. For repeated timed
# stations with no match, do not guess an occurrence.
sub _endpoint {
	my ($route, $eva, $name, $plan, $real, $event, $last) = @_;
	my @matches = grep {
		my $stop = $route->[$_];
		(defined $eva && defined $stop->[1] && $eva == $stop->[1])
		  || (defined $name && defined $stop->[0] && $name eq $stop->[0])
	} 0 .. $#$route;
	return -1 unless @matches;
	return $matches[0] if @matches == 1;
	my @exact_plan = grep {
		$plan && ($route->[$_][2]{"sched_$event"} // 0) == $plan
	} @matches;
	my @exact_real = grep {
		$real && ($route->[$_][2]{"rt_$event"} // 0) == $real
	} @matches;
	my @timeless = grep {
		!($route->[$_][2]{"sched_$event"} || $route->[$_][2]{"rt_$event"})
	} @matches;
	my @best = @exact_plan ? @exact_plan : @exact_real ? @exact_real : @timeless;
	return @best ? $best[$last ? -1 : 0] : -1;
}

sub route_indexes {
	my ($j) = @_;
	my $route = $j->{route} // [];
	return (-1, -1) unless @$route;
	return (
		_endpoint($route, $j->{from_eva}, $j->{from_name},
			$j->{sched_dep_ts}, $j->{rt_dep_ts}, 'dep', 0),
		_endpoint($route, $j->{to_eva}, $j->{to_name},
			$j->{sched_arr_ts}, $j->{rt_arr_ts}, 'arr', 1),
	);
}

# Keep the original stop records when the new list is an ordered subset.
# If insertions/reordering prevent that, preserve individually unambiguous
# stops rather than losing all their coordinates/times. Newly inserted or
# ambiguous repeated occurrences use the station lookup, without old times.
sub reconcile_route {
	my ($old, $names, $lookup) = @_;
	my @ordered;
	for my $stop (@$old) {
		last if @ordered == @$names;
		push @ordered, $stop if $stop->[0] eq $names->[@ordered];
	}
	# A subset containing fewer occurrences of a repeated station is not
	# necessarily the first occurrence; do not attach its old timestamps.
	my (%old_count, %new_count, %only);
	for my $stop (@$old) {
		$old_count{$stop->[0]}++;
		$only{$stop->[0]} = $stop;
	}
	$new_count{$_}++ for @$names;
	if (@ordered == @$names && !grep {
		($old_count{$_} // 0) > 1 && $new_count{$_} != $old_count{$_}
	} @$names) {
		return \@ordered;
	}
	# When the old route is a subsequence of the new one, align the
	# preserved occurrences in order. Never reuse repeated occurrences
	# if their counts changed, because the insertion/removal is ambiguous.
	my %aligned;
	my $i = 0;
	for my $n (0 .. $#$names) {
		if ($i < @$old && $old->[$i][0] eq $names->[$n]) {
			$aligned{$n} = $old->[$i];
			$i++;
		}
	}
	%aligned = () if $i != @$old;
	my @result;
	for my $n (0 .. $#$names) {
		my $name = $names->[$n];
		if ($aligned{$n} && $new_count{$name} == $old_count{$name}) {
			push @result, $aligned{$n};
		}
		elsif (($old_count{$name} // 0) == 1 && $new_count{$name} == 1) {
			push @result, $only{$name};
		}
		else {
			push @result, $lookup->($name);
		}
	}
	return \@result;
}

# A pure date/time shift of a manual ride can preserve the entire stop
# timetable by applying exactly the same elapsed-time shift. Unequal
# corrections must not fabricate intermediate times.
sub shift_route_times {
	my ($old, $new) = @_;
	my $delta;
	for my $key (qw(sched_dep_ts sched_arr_ts rt_dep_ts rt_arr_ts)) {
		my ($before, $after) = ($old->{$key}, $new->{$key});
		next if !$before && !$after;
		return unless $before && $after;
		my $difference = $after - $before;
		$delta //= $difference;
		return if $delta != $difference;
	}
	return unless $delta;
	my $changed = 0;
	my @route = map {
		my ($name, $id, $data) = @$_;
		my %copy = %{$data // {}};
		for my $key (qw(sched_arr sched_dep rt_arr rt_dep)) {
			next unless $copy{$key};
			$copy{$key} += $delta;
			$changed = 1;
		}
		[$name, $id, \%copy]
	} @{$old->{route} // []};
	return $changed ? \@route : undef;
}


# Manual entries store a copied real timestamp when only a schedule/estimate
# is available. Move a copied value along with a planned-time correction,
# unless the form explicitly changes that real value too. Never invent
# punctuality merely because the copied values happen to be equal.
# Epoch-only helper, so the same logic is tested independent of DateTime/DB.
sub manual_time_edit {
	my ($journey, $changes, $quality, $quality_changed) = @_;
	my %times = %$changes;
	my %data = %{ $journey->{user_data} // {} };
	my $old_quality = $data{time_quality} // '';
	my %comparison = %{ $data{time_comparison} // {} };
	my $changed = $quality_changed;
	for my $event (qw(dep arr)) {
		my ($p, $r) = ("sched_${event}_ts", "rt_${event}_ts");
		my ($old_p, $old_r) = @{$journey}{$p, $r};
		if (($quality eq 'timetable' || $quality eq 'estimated')
			&& ($old_quality eq 'timetable' || $old_quality eq 'estimated')
			&& exists $times{$p} && !exists $times{$r}
			&& (!$old_r || (defined $old_p && $old_p == $old_r))) {
			$times{$r} = $times{$p};
		}
		next unless exists $times{$p} || exists $times{$r} || $quality_changed;
		$changed = 1;
		my ($new_p, $new_r) = ($times{$p} // $old_p, $times{$r} // $old_r);
		if ($quality eq 'actual' && $new_p && $new_r
			&& ($new_p != $new_r || ($old_quality eq 'actual' &&
				(has_time_comparison($comparison{$event}) || ($old_p && $old_r && $old_p != $old_r))))) {
			$comparison{$event} = 1;
		}
		else {
			delete $comparison{$event};
		}
	}
	if ($changed) {
		if (length $quality) { $data{time_quality} = $quality; }
		else { delete $data{time_quality}; }
		if (%comparison) { $data{time_comparison} = \%comparison; }
		else { delete $data{time_comparison}; }
	}
	return (\%times, \%data);
}

1;
