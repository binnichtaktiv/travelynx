package Travelynx::Command::worker;

# Copyright (C) 2020-2023 Birte Kristina Friesel
#
# SPDX-License-Identifier: AGPL-3.0-or-later
use Mojo::Base 'Mojolicious::Command';
use Mojo::IOLoop;
use List::Util qw(min);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);

has description => 'travelynx background worker';

has usage => sub { shift->extract_usage };

sub run {
	my ($self) = @_;

	# work and maintenance are synchronous CLI commands. Mojo::Promise::wait
	# is a no-op inside an already running IOLoop. Calling work from a recurring
	# timer therefore lets the rest of the pass run before a backend reply,
	# and can start another pass while callbacks from the old pass remain.
	die 'worker must run outside an active IOLoop' if Mojo::IOLoop->is_running;
	my %interval = (work => 180, maintenance => 36000);
	my $started = clock_gettime(CLOCK_MONOTONIC);
	my %due = map { $_ => $started + $interval{$_} } keys %interval;

	my $stop = 0;
	local $SIG{TERM} = sub { $stop = 1 };
	local $SIG{INT} = sub { $stop = 1 };

	while (!$stop) {
		for my $job (qw(work maintenance)) {
			last if $stop;
			next if clock_gettime(CLOCK_MONOTONIC) < $due{$job};
			my $ok = eval { $self->app->start($job); 1 };
			if (!$ok) {
				$self->app->log->error("worker: $job failed: $@");
			}
			# No catch-up storm after a slow or failed request. The next
			# pass starts only after the previous invocation has returned.
			$due{$job} = clock_gettime(CLOCK_MONOTONIC) + $interval{$job};
		}
		last if $stop;
		my $delay = min(values %due) - clock_gettime(CLOCK_MONOTONIC);
		sleep($delay) if $delay > 0;
	}
}

1;

__END__

=head1 SYNOPSIS

  Usage: index.pl worker

  Background worker for cron-less setups, e.g. Docker.

  Calls "index.pl work" every 3 minutes and "index.pl maintenance" every 10 hours.
