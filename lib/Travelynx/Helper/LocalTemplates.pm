package Travelynx::Helper::LocalTemplates;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';
use File::Spec;

our @EXPORT_OK = qw(legal_template_available);

sub legal_template_available {
    my ($paths, $name) = @_;
    return 0 unless defined $name
        && ($name eq 'imprint' || $name eq 'terms-of-service');
    for my $directory (@$paths) {
        my $file = File::Spec->catfile($directory, "$name.html.ep");
        return 1 if -f $file && -r $file;
    }
    return 0;
}

1;
