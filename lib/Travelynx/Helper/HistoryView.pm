package Travelynx::Helper::HistoryView;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';
use Travelynx::Helper::JourneyDetails qw(format_duration journey_timing);
use Travelynx::Helper::TrainLabel qw(train_label);

our @EXPORT_OK = qw(history_matches_query format_stat_minutes rank_history);

# Search independent terms across origin, destination, train and operator.
# Include compact versions of train identifiers so RE6 and RE 6, or ICE123
# and ICE 123, work regardless of how the backend stores the line/number.
sub history_matches_query {
	my ($journey, $query) = @_;
	$query = lc($query // '');
	# Keep a typed train designation together, rather than accidentally
	# matching a different line and an unrelated numeric train ID.
	$query =~ s/\b(ice|ic|ec|ece|en|nj|rjx?|tgv|ire|re|rb|ir|s)\s+(?=[0-9])/$1/g;
	my @terms = grep { length } split /\s+/, $query;
	return 1 unless @terms;
	my $data = $journey->{user_data} // {};
	my @train = map { $_ // '' } @{$journey}{qw(type line no)};
	my @labels = ($train[1], "$train[0] $train[1]", "$train[0] $train[2]", train_label($journey));
	my @compact = map { s/\s+//gr } @labels;
	my $haystack = lc join ' ', map { $_ // '' } (
		@{$journey}{qw(from_name to_name from_ds100 to_ds100)},
		@train, @labels, @compact, $data->{operator},
		@{$data->{operators} // []}
	);
	for my $term (@terms) {
		return 0 if index($haystack, $term) < 0;
	}
	return 1;
}

# Statistics have always been displayed to whole minutes. Keep that
# precision and signed cumulative delays, but match the detail page's units.
sub format_stat_minutes {
	my ($minutes) = @_;
	return '' unless defined $minutes;
	my $total = int(abs($minutes));
	return ($minutes < 0 && $total ? '-' : '')
		. (format_duration($total * 60) || '0 min');
}

# Keep only trustworthy values for delay and actual-duration rankings.
# Planned-only and estimated rides remain eligible for the planned-duration
# ranking. Preserve the old ranking limit and deterministic ID tie-breaker.
sub rank_history {
	my ($key, $order, @journeys) = @_;
	my @ranked;
	for my $journey (@journeys) {
		next if $journey->{cancelled};
		my $timing = journey_timing($journey);
		my $value = $key eq 'sched_duration' ? $timing->{scheduled}
			: $key eq 'rt_duration' ? ($timing->{approximate} ? undef : $timing->{duration})
			: $timing->{$key};
		push @ranked, {%$journey, rank_value => $value} if defined $value;
	}
	my $direction = $order eq 'asc' ? 1 : -1;
	@ranked = sort {
		$direction * ($a->{rank_value} <=> $b->{rank_value} || $a->{id} <=> $b->{id})
	} @ranked;
	splice @ranked, 100 if @ranked > 100;
	return @ranked;
}

1;
