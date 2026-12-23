# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use IPC::Open3;
use File::Temp qw(tempfile);
my ($in, $ip) = tempfile(UNLINK => 1);
my ($out, $op) = tempfile(UNLINK => 1);
my ($err, $ep) = tempfile(UNLINK => 1);
print {$in} 'test input';
seek($in, 0, 0) or die $!;
my $pid = open3('<&'.fileno($in), '>&'.fileno($out), '>&'.fileno($err),
    'timeout', '--kill-after=1s', '5s', $^X, '-e', 'print scalar <STDIN>; warn "diagnostic\n"');
waitpid($pid, 0);
is($?, 0, 'child exits successfully');
seek($out, 0, 0); seek($err, 0, 0);
is(scalar <$out>, 'test input', 'input and output redirected');
is(scalar <$err>, "diagnostic\n", 'stderr captured');
system('timeout', '--kill-after=1s', '0.1s', $^X, '-e', 'sleep 10');
is($? >> 8, 124, 'timeout stops child');
done_testing();
