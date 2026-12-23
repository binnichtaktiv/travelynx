#!/usr/bin/env perl
# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../lib";
use Travelynx::Helper::LocalTemplates qw(legal_template_available);

my $first = tempdir(CLEANUP => 1);
my $second = tempdir(CLEANUP => 1);
my @paths = ($first, $second);
ok(!legal_template_available(\@paths, 'imprint'), 'absent imprint is not available');
ok(!legal_template_available(\@paths, 'terms-of-service'), 'absent terms are not available');

mkdir "$first/imprint.html.ep" or die $!;
ok(!legal_template_available(\@paths, 'imprint'), 'auto-created directory is not a template');

for my $name (qw(imprint terms-of-service privacy)) {
    open my $fh, '>', "$second/$name.html.ep" or die $!;
    print {$fh} 'test fixture';
    close $fh or die $!;
}
ok(legal_template_available(\@paths, 'imprint'), 'regular file in later template directory found');
ok(legal_template_available(\@paths, 'terms-of-service'), 'terms file found');
ok(!legal_template_available(\@paths, 'privacy'), 'account privacy is not a legal template');
ok(!legal_template_available(\@paths, '../imprint'), 'arbitrary paths not accepted');

my $root = "$FindBin::Bin/..";
ok(-f "$root/templates/privacy.html.ep" && !-l "$root/templates/privacy.html.ep",
    'account privacy template remains an ordinary source file');
open my $df, '<', "$root/Dockerfile" or die $!;
my $dockerfile = do { local $/; <$df> };
unlike($dockerfile, qr/ln\s+[^\n]*privacy\.html\.ep/, 'Docker does not replace account privacy');
done_testing;
