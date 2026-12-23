#!/usr/bin/env perl
# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Mojo::Home;
use Mojolicious;
use Travelynx::Helper::Security qw(cookie_secret_issues);

die "Usage: check-cookie-secrets.pl\n" if @ARGV;

# Use the same Config plugin, application moniker, MOJO_CONFIG and mode as
# the web application, without starting Travelynx, migrations or workers.
# Config is trusted Perl code; suppress its ordinary output and any errors
# (which can contain secret values).
my ($secrets, $loaded);
{
	open my $sink, '>', '/dev/null' or die "Cannot open output sink\n";
	open my $saved_out, '>&', \*STDOUT or die "Cannot save output handle\n";
	open my $saved_err, '>&', \*STDERR or die "Cannot save error handle\n";
	open STDOUT, '>&', $sink or die "Cannot redirect output\n";
	open STDERR, '>&', $sink or die "Cannot redirect errors\n";
	$loaded = eval {
		my $app = Mojolicious->new(
			home => Mojo::Home->new($ENV{MOJO_HOME} || "$FindBin::Bin/.."),
			moniker => 'travelynx',
			mode => ($ENV{MOJO_MODE} || 'production'),
		);
		$app->plugin('Config');
		$secrets = $app->config->{secrets};
		1;
	};
	open STDOUT, '>&', $saved_out or die "Cannot restore output\n";
	open STDERR, '>&', $saved_err or die "Cannot restore errors\n";
}
unless ($loaded) {
	print STDERR "ERROR: Could not load configuration (details withheld for security reasons).\n";
	exit 1;
}

my @issues = cookie_secret_issues($secrets);
if (@issues) {
	print STDERR "ERROR: Check cookie secrets:\n", map { "  - $_\n" } @issues;
	exit 1;
}
print "OK: ", scalar(@$secrets), " cookie secret(s), format check passed.\n";
print "Random generation and previous disclosure cannot be verified.\n";
