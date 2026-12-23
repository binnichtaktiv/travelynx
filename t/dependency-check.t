#!/usr/bin/env perl
# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use FindBin;
use IPC::Open3;
use Symbol qw(gensym);

my $dir = tempdir(CLEANUP => 1);
make_path("$dir/Fixture");
my $script = "$FindBin::Bin/../scripts/check-dependencies.pl";

sub write_text {
    my ($path, $text) = @_;
    open my $fh, '>', $path or die "$path: $!";
    print {$fh} $text;
    close $fh or die "$path: $!";
}

write_text("$dir/Fixture/Present.pm", "package Fixture::Present; our \$VERSION = '1.23'; 1;\n");

sub check {
    my ($cpanfile) = @_;
    my $path = "$dir/cpanfile";
    write_text($path, $cpanfile);
    my $err = gensym;
    my $pid = open3(my $in, my $out, $err, $^X, "-I$dir", $script, $path);
    close $in;
    local $/;
    my $stdout = <$out> // '';
    my $stderr = <$err> // '';
    waitpid($pid, 0);
    return ($? >> 8, $stdout, $stderr);
}

my ($status, $out, $err) = check(<<'CPANFILE');
requires 'perl', '5.014';
requires 'Fixture::Present', '>= 1.2';
requires 'Fixture::Present', '< 2.0';
requires 'File::Spec';
CPANFILE
is($status, 0, 'installed versions meet runtime requirements');
like($out, qr/Perl interpreter: v5\./, 'actual interpreter is reported');
like($out, qr/Fixture::Present\s+1\.23\s+OK/, 'actual module version reported');
like($out, qr/File::Spec\s+\S+\s+OK/, 'unversioned requirement checked');
is($err, '', 'no error messages on success');

($status, $out, $err) = check("requires 'Fixture::Present', '2.0';\n");
is($status, 1, 'too-old package fails check');
like($out, qr/Fixture::Present\s+1\.23\s+FAIL/, 'old installed version shown');
like($err, qr/does not satisfy 2\.0/, 'minimum version shown');

($status, $out, $err) = check("requires 'perl', '99.0';\n");
is($status, 1, 'too-old interpreter fails check');
like($out, qr/perl\s+v5\..*FAIL/, 'interpreter requirement checked');

($status, $out, $err) = check("requires 'Fixture::Missing';\n");
is($status, 1, 'missing module fails check');
like($err, qr/Fixture::Missing: cannot load/, 'missing module identified');

($status, $out, $err) = check("on test => sub { requires 'Fixture::Missing'; };\n");
isnt($status, 0, 'unsupported DSL is not silently ignored');
like($err, qr/Cannot evaluate/, 'unsupported cpanfile is reported');

done_testing;
