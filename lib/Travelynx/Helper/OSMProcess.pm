package Travelynx::Helper::OSMProcess;
# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use IPC::Open3;
use File::Temp ();

use Travelynx::Helper::OSMConfig qw(timeout_seconds);

sub start {
    my ($class, $input, @command) = @_;
    my ($in, $out, $err) = map { File::Temp->new } 1..3;
    print {$in} $input or die "Router input: $!";
    seek($in, 0, 0) or die "Router input rewind: $!";
    my $timeout = timeout_seconds();
    my $pid = open3('<&'.fileno($in), '>&'.fileno($out), '>&'.fileno($err),
        'timeout', '--kill-after=5s', $timeout . "s", 'nice', '-n', '5', @command);
    return bless {pid => $pid, in => $in, out => $out, err => $err, timeout => $timeout}, $class;
}

sub finish {
    my ($self) = @_;
    my $pid = delete $self->{pid};
    die 'Router already collected' unless defined $pid;
    my $wait;
    do { $wait = waitpid($pid, 0) } while $wait == -1 && $!{EINTR};
    my $status = $?;
    return (undef, 'Router wait failed') if $wait != $pid;
    my ($out, $err) = @{$self}{qw(out err)};
    seek($out, 0, 0) or die "Router output rewind: $!";
    seek($err, 0, 0) or die "Router stderr rewind: $!";
    if ($status != 0) {
        my $diagnostic = '';
        my $size = -s $err;
        seek($err, $size - 2000, 0) if defined $size and $size > 2000;
        read($err, $diagnostic, 2000);
        $diagnostic =~ s/\s+/ /g;
        $diagnostic =~ s/\s+$//;
        return (undef, "timeout: " . $self->{timeout} . "s" .
            (length($diagnostic) ? "; $diagnostic" : "")) if ($status >> 8) == 124;
        return (undef, "exit " . ($status >> 8) . " (signal " . ($status & 127) . "): $diagnostic");
    }
    my $json = '';
    defined read($out, $json, 32 * 1024 * 1024 + 1) or die "Router read: $!";
    return (undef, 'Router output too large') if length($json) > 32 * 1024 * 1024;
    return ($json, undef);
}

# On an exception, reap outstanding children; GNU timeout bounds the wait.
sub DESTROY {
    my ($self) = @_;
    if (my $pid = delete $self->{pid}) {
        my $wait;
        do { $wait = waitpid($pid, 0) } while $wait == -1 && $!{EINTR};
    }
}
1;
