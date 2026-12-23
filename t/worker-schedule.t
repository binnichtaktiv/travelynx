# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
BEGIN {
	plan skip_all => 'Mojolicious unavailable' unless eval {require Mojo::Base; require Mojo::Promise; 1};
}
use Travelynx::Command::worker;

{
	package Local::SchedulerApp;
	sub start {
		my ($self, $command) = @_;
		push @{$self->{calls}}, $command;
		die 'Unexpected active loop' if Mojo::IOLoop->is_running;
		if ($command eq 'work') {
			if (@{$self->{calls}} == 1) {
				die "simulated outage\n";
			}
			Mojo::Promise->timer(0.001)->then(sub { $self->{finished}++ })->wait;
		}
	}
	sub log { $_[0] }
	sub error { push @{$_[0]{errors}}, $_[1] }
	package Local::Scheduler;
	our @ISA = ('Travelynx::Command::worker');
	sub app { $_[0]{app} }
}

my $app = bless {calls => [], errors => [], finished => 0}, 'Local::SchedulerApp';
my $command = bless {app => $app}, 'Local::Scheduler';
my $now = 0;
{
	no warnings qw(redefine once);
	local *Travelynx::Command::worker::clock_gettime = sub { $now };
	local *Travelynx::Command::worker::sleep = sub {
		my ($delay) = @_;
		if ($now == 360) {
			$now = 36000; # jump ahead: no backlog of scheduled jobs
		}
		elsif ($now >= 36000) {
			kill 'TERM', $$;
		}
		else {
			$now += $delay;
		}
	};
	$command->run;
}
is_deeply($app->{calls}, [qw(work work work maintenance)], 'failed pass does not stop future work or maintenance');
is($app->{finished}, 2, 'backend promises finished before returning from each pass');
is(scalar @{$app->{errors}}, 1, 'failure logged exactly once');
like($app->{errors}[0], qr/simulated outage/, 'failure reason retained');
done_testing;
