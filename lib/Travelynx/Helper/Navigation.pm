package Travelynx::Helper::Navigation;

use strict;
use warnings;
use Exporter 'import';
use Travelynx::Helper::Security qw(internal_redirect);

our @EXPORT_OK = qw(back_target journey_add_source);

# Only a valid journey ID can establish a return context. The connection
# form takes precedence over repetition, matching the journey entry workflow.
sub journey_add_source {
	my ($connect_from, $repeat_from) = @_;
	for my $source ([connect_from => $connect_from], [repeat_from => $repeat_from]) {
		my $id = $source->[1];
		return @$source if defined $id && !ref $id
			&& $id =~ /\A[1-9][0-9]{0,9}\z/ && $id <= 2147483647;
	}
	return ();
}

sub back_target {
	my ($path, %opt) = @_;
	return undef if $path eq '/';
	return '/' if !$opt{authenticated} && $path =~ m{\A/(?:account|history|journey|checkin|s|timeline)(?:/|\z)};

	if ($path eq '/account/select_backend' && $opt{authenticated}) {
		my $target = internal_redirect($opt{redirect_to});
		return '/' if ($opt{redirect_to} // '') eq '/';
		# Only return to a known context, never a download or token URL.
		return $target if $target =~ m{\A/(?:account|checkin/add|journey/add|s/[^?#]+)(?:[?#].*)?\z};
		return '/account';
	}
	return '/account/social' if $path =~ m{\A/account/social/} && $opt{authenticated};
	return '/account' if $path =~ m{\A/account/} && $opt{authenticated};
	return "/history/$1" if $path =~ m{\A/history/(\d{4})/(?:\d{1,2}|review)\z};
	return "/history/$1" if $path =~ m{\A/history/day/(\d{4})-\d{2}-\d{2}(?:\.gpx)?\z};
	return '/history' if $path =~ m{\A/(?:history/|cancelled\z|fgr\z)};
	return "/journey/$1" if $path =~ m{\A/journey/(\d+)/route-correction\z};
	if ($path eq '/journey/add') {
		my ($source, $id) = journey_add_source($opt{connect_from}, $opt{repeat_from});
		return defined $id ? "/journey/$id" : '/';
	}
	if ($path eq '/journey/edit' || $path eq '/journey/visibility') {
		return "/journey/$opt{id}" if defined $opt{id} && $opt{id} =~ /\A[0-9]+\z/;
		return '/' if $path eq '/journey/visibility';
	}
	return '/history' if $path =~ m{\A/journey/\d+\z};
	return "/p/$1" if $path =~ m{\A/p/([a-zA-Z0-9_-]+)/j/\d+\z};
	return "/status/$1" if $path =~ m{\A/status/([a-zA-Z0-9_-]+)/[^/]+\z};
	return '/login' if $path =~ m{\A/(?:register|recover(?:/.*)?|reg/.*)\z};
	return '/about' if $path eq '/changelog';
	return '/login' if defined $opt{registration_path} && $path eq $opt{registration_path};
	return '/';
}

1;
