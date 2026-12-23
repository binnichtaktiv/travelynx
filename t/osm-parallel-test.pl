# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
use Travelynx::Helper::OSMProcess;
use Travelynx::Helper::OSMConfig qw(parallelism);
use File::Temp qw(tempdir);
{
    local $ENV{TRAVELYNX_OSM_PARALLEL};
    delete $ENV{TRAVELYNX_OSM_PARALLEL};
    is(parallelism(), 2, 'default');
    for (1..3) { $ENV{TRAVELYNX_OSM_PARALLEL} = $_; is(parallelism(), $_, 'valid concurrency'); }
    $ENV{TRAVELYNX_OSM_PARALLEL} = 4;
    ok(!eval { parallelism(); 1 }, 'invalid concurrency rejected');
}
my $dir = tempdir(CLEANUP => 1);
my @tasks;
for my $i (1..3) {
    push @tasks, Travelynx::Helper::OSMProcess->start("input $i", $^X, '-e', q{
        my ($dir,$i) = @ARGV;
        open my $fh, '>', "$dir/$i" or die $!; close $fh;
        for (1..100) { last if -e "$dir/1" && -e "$dir/2" && -e "$dir/3"; select undef,undef,undef,.05; }
        die 'not concurrent' unless -e "$dir/1" && -e "$dir/2" && -e "$dir/3";
        print scalar <STDIN>;
    }, $dir, $i);
}
for my $i (1..3) {
    my ($result,$error) = $tasks[$i-1]->finish;
    is($error, undef, 'parallel process succeeded');
    is($result, "input $i", 'isolated process output');
}
my $bad = Travelynx::Helper::OSMProcess->start('', $^X, '-e', 'warn "test error"; exit 2');
my ($result,$error) = $bad->finish;
like($error, qr/test error/, 'failure diagnostics');
{
    local $ENV{TRAVELYNX_OSM_TIMEOUT} = 1;
    my $timed = Travelynx::Helper::OSMProcess->start('', $^X, '-e', 'warn "last progress marker\n"; sleep 10');
    my ($result,$error) = $timed->finish;
    like($error, qr/^timeout: 1s; last progress marker/, 'timeout retains stderr');
}
done_testing;
