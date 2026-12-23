# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir tempfile);
use IPC::Open3 qw(open3);
use FindBin;
use lib "$FindBin::Bin/../lib";
use Travelynx::Helper::Security qw(cookie_secret_issues secure_token);

my $key = secure_token();
my $other = secure_token();
is_deeply([cookie_secret_issues([$key])], [], 'generated secret accepted');
is_deeply([cookie_secret_issues([$key, $other])], [], 'multiple distinct secrets');
for my $invalid (undef, '', {}, [], 'default', [undef], [{}], ['short'],
	['abcdefgh' x 5], ['0123456789abcdef' x 4], ['a' x 64], ['change-me-to-a-long-custom-secret']) {
	ok(scalar(cookie_secret_issues($invalid)), 'invalid secret configuration flagged');
}
like(join(' ', cookie_secret_issues([$key, $key])), qr/duplicate key/, 'duplicate detected');
my $weak = 'change-me-to-a-long-custom-secret';
my @issues = cookie_secret_issues([$key, $weak]);
like(join(' ', @issues), qr/Secret 2:/, 'weak legacy validation key detected');
unlike(join(' ', @issues), qr/\Q$weak\E|\Q$key\E/, 'no credentials in diagnostics');

SKIP: {
	skip 'Mojolicious unavailable', 8 unless eval { require Mojolicious; 1 };
	my $dir = tempdir(CLEANUP => 1);
	local $ENV{MOJO_CONFIG} = "$dir/test.conf";
	local $ENV{MOJO_MODE} = 'production';
	my $script = "$FindBin::Bin/../scripts/check-cookie-secrets.pl";

	sub write_config {
		my ($path, $content) = @_;
		open my $file, '>', $path or die $!;
		print {$file} $content;
		close $file or die $!;
	}

	sub run_check {
		my ($script) = @_;
		# Include stderr without using a shell or interpolating secrets.
		my ($err, $path) = tempfile(UNLINK => 1);
		my $pid = open3(my $in, my $out, '>&' . fileno($err), $^X, $script);
		close $in;
		my $text = do { local $/; <$out> } // '';
		close $out;
		waitpid($pid, 0);
		my $status = $? >> 8;
		seek($err, 0, 0) or die $!;
		$text .= do { local $/; <$err> } // '';
		close $err;
		return ($status, $text);
	}

	write_config($ENV{MOJO_CONFIG}, "+{ secrets => ['$key'] }");
	my ($status, $out) = run_check($script);
	is($status, 0, 'valid config succeeds');
	like($out, qr/OK: 1 cookie secret/, 'check count');
	unlike($out, qr/\Q$key\E/, 'key never output');

	write_config("$dir/test.production.conf", "+{ secrets => ['$weak'] }");
	($status, $out) = run_check($script);
	is($status, 1, 'production override is checked');
	unlike($out, qr/\Q$weak\E|\Q$key\E/, 'no weak override key output');
	unlink "$dir/test.production.conf" or die $!;

	write_config($ENV{MOJO_CONFIG}, "warn '$key'; die '$weak';");
	($status, $out) = run_check($script);
	is($status, 1, 'broken configuration fails');
	unlike($out, qr/\Q$weak\E|\Q$key\E/, 'configuration exceptions redacted');
	unlink $ENV{MOJO_CONFIG} or die $!;
	($status, $out) = run_check($script);
	is($status, 1, 'missing file fails');
}
done_testing;
