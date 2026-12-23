package Travelynx::Helper::BackendError;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(backend_error_status);

# Classification for external station/journey requests, not local exceptions.
# Error wording is backend-specific; avoid exposing provider URLs, credentials
# or raw response bodies in an HTML error page.
sub backend_error_status {
	my ($error) = @_;
	$error = defined $error ? "$error" : '';
	return 504 if $error =~ /(?:time[ -]?out|timed out|deadline exceeded)/i;
	return 404 if $error =~ /\A(?:unknown station|unbekannte station|unable to find station)/i;
	return 502;
}

1;
