#!/usr/bin/env perl
# SPDX-License-Identifier: AGPL-3.0-or-later
# Check the direct runtime requirements from this project's cpanfile using
# the actual interpreter (no network, database or generated version file).
use strict;
use warnings;
use CPAN::Meta::Requirements;
use File::Spec;
use FindBin;

my $file = File::Spec->rel2abs(shift // "$FindBin::Bin/../cpanfile");
die "Usage: check-dependencies.pl [cpanfile]\n" if @ARGV;

# The project's cpanfile contains only unconditional runtime requires.
# Use Perl's normal version constraints and fail on unsupported DSL statements
# rather than silently ignoring dependencies or needing a runtime CPAN client.
my $requirements = CPAN::Meta::Requirements->new;
sub requires {
    my ($module, $constraint) = @_;
    die "Invalid requirement: $module\n"
        unless $module =~ /\A[A-Za-z_]\w*(?:::[A-Za-z_]\w*)*\z/;
    $requirements->add_string_requirement($module, $constraint // '0');
    return 1;
}

my $loaded = do $file;
die "Cannot evaluate $file: $@\n" if $@;
die "Cannot read $file: $!\n" unless defined $loaded;
die "No runtime requirements in $file\n" unless $requirements->required_modules;

print "Perl interpreter: $^V ($^X)\n";
my $failed = 0;
for my $module (sort $requirements->required_modules) {
    my $constraint = $requirements->requirements_for_module($module);
    my $installed = eval {
        if ($module eq 'perl') {
            "$^V";
        }
        else {
            (my $path = "$module.pm") =~ s{::}{/}g;
            require $path;
            $module->VERSION;
        }
    };
    if ($@) {
        warn "$module: cannot load: $@";
        $failed = 1;
        next;
    }

    my $ok = eval { $requirements->accepts_module($module, $installed // '0') };
    printf "%-40s %-16s %s (%s)\n", $module, $installed // 'unknown',
        $ok ? 'OK' : 'FAIL', $constraint;
    if (!$ok) {
        warn "$module: installed version does not satisfy $constraint\n";
        $failed = 1;
    }
}

exit($failed ? 1 : 0);
