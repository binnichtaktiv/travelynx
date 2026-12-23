package Travelynx::Helper::TraewellingConfig;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(traewelling_enabled);

# An installed integration is not necessarily configured or wanted.
sub traewelling_enabled {
	my ($config) = @_;
	return 0 if $config->{disable_traewelling} // 1;
	my $settings = $config->{traewelling};
	return 0 unless ref($settings) eq 'HASH';
	my $oauth = $settings->{oauth};
	return 0 unless ref($oauth) eq 'HASH';
	return (length($oauth->{id} // '') && length($oauth->{secret} // '')) ? 1 : 0;
}

1;
