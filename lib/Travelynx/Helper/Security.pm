package Travelynx::Helper::Security;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';
use Digest::SHA qw(hmac_sha256_hex);
use JSON::PP ();

our @EXPORT_OK = qw(random_bytes secure_token session_stamp share_signature token_matches internal_redirect cookie_secret_issues);

sub random_bytes {
	my ($size) = @_;
	open my $fh, '<:raw', '/dev/urandom' or die "Cannot open system random source: $!";
	my $bytes = '';
	while (length($bytes) < $size) {
		my $n = read($fh, $bytes, $size - length($bytes), length($bytes));
		die 'Cannot read system random source' unless $n;
	}
	close $fh;
	return $bytes;
}

sub secure_token { return unpack('H*', random_bytes(32)); }

# Local configuration audit, not an entropy estimator. All configured keys,
# including legacy verification keys, must be checked; never return a key.
sub cookie_secret_issues {
	my ($secrets) = @_;
	return ('secrets is missing or is not a nonempty list')
		unless ref($secrets) eq 'ARRAY' && @$secrets;

	my (@issues, %seen);
	for my $i (0 .. $#$secrets) {
		my $key = $secrets->[$i];
		my $label = 'Secret ' . ($i + 1);
		if (!defined $key || ref($key)) {
			push @issues, "$label: not a string";
			next;
		}
		push @issues, "$label: fewer than 32 characters" if length($key) < 32;
		push @issues, "$label: duplicate key" if $seen{$key}++;
		my %characters = map { $_ => 1 } split //, $key;
		if (keys(%characters) < 8
			|| $key =~ /\A(.{1,32})\1+\z/s
			|| $key =~ /\A(?:change[ _-]*me|replace[ _-]*me|your[ _-]*secret|password|mojolicious|travelynx)/i) {
			push @issues, "$label: suspicious pattern or placeholder";
		}
	}
	return @issues;
}

# Password changes revoke every old session. Neither the hash nor the
# stamp is exported through a user/profile API.
sub session_stamp {
	my ($hash) = @_;
	return unless defined $hash && length $hash;
	return hmac_sha256_hex('travelynx/session/v1', $hash);
}

# Separate domains for archive links and live links that survive checkout.
# A live link can be exchanged for an archive link only after validation.
sub share_signature {
	my ($secret, $uid, $mode, $ride) = @_;
	return unless defined $secret && length $secret && defined $uid && $ride;
	my @fields;
	if ($mode eq 'archive') {
		my $id = $ride->{id} // $ride->{journey_id};
		return unless defined $id;
		@fields = ($id);
	}
	elsif ($mode eq 'live') {
		my $departure = $ride->{sched_dep_ts};
		$departure //= $ride->{sched_departure}->epoch if $ride->{sched_departure};
		my $eva = $ride->{from_eva} // $ride->{dep_eva};
		return unless defined $departure && defined $eva && defined $ride->{checkin_ts}
			&& defined $ride->{backend_id};
		@fields = (0 + $ride->{checkin_ts}, 0 + $departure, 0 + $eva, 0 + $ride->{backend_id});
	}
	else { return; }
	return hmac_sha256_hex(JSON::PP->new->utf8->encode(['travelynx/share/v1', 0 + $uid,
		$mode, @fields]), $secret);
}

sub token_matches {
	my ($expected, $provided) = @_;
	return 0 unless defined $expected && defined $provided
		&& $expected =~ /\A[0-9a-f]{64}\z/ && $provided =~ /\A[0-9a-f]{64}\z/;
	my $diff = 0;
	for my $i (0 .. 63) {
		$diff |= ord(substr($expected, $i, 1)) ^ ord(substr($provided, $i, 1));
	}
	return $diff == 0;
}

sub internal_redirect {
	my ($path) = @_;
	# Accept app-local absolute paths, not protocol-relative or backslash
	# URLs, control characters, or encoded separators at the beginning.
	return '/' unless defined $path && $path =~ m{\A/(?![/\\])}
		&& $path !~ /[\\\x00-\x20\x7f]/ && $path !~ m{\A/(?:%2f|%5c)}i;
	return $path;
}

1;
