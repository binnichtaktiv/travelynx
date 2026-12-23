package Travelynx::Command::osmworker;

# SPDX-License-Identifier: AGPL-3.0-or-later
use Mojo::Base 'Mojolicious::Command';
use Mojo::IOLoop;
use Travelynx::Helper::OSMConfig qw(nightly_enabled);

has description => 'Background worker for OSM route reconstruction';
has usage       => sub { shift->extract_usage };

sub run {
	my ($self) = @_;

	# The one-shot processor owns the advisory lock for one pass, releases
	# it on every exit and recovers abandoned running jobs on the next pass.
	my $busy = 0;
	my $next_nightly_check = 0;
	Mojo::IOLoop->recurring(
		5 => sub {
			return if $busy;
			$busy = 1;

			my $ok = eval {
				require Travelynx::Command::osmroutes;
				# The normal queue is polled every five seconds. Scheduling
				# needs at most one check every five minutes.
				my $check_nightly = nightly_enabled() && time >= $next_nightly_check;
				my $check_time = time;
				my $processed = Travelynx::Command::osmroutes->new(app => $self->app)->run($check_nightly);
				$next_nightly_check = $check_time + 300 if $check_nightly && $processed;
				1;
			};
			if ( not $ok ) {
				$self->app->log->error(
					'OSM background worker: ' . ( $@ || 'unknown error' )
				);
			}
			$busy = 0;
		}
	);

	Mojo::IOLoop->start if not Mojo::IOLoop->is_running;
}

1;

__END__

=head1 SYNOPSIS

  Usage: index.pl osmworker

  Dedicated background worker for queued OSM route reconstruction jobs.
