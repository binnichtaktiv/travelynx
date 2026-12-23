package Travelynx::Helper::Assets;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';
use Digest::SHA ();
use File::Copy qw(copy);
use File::Find qw(find);
use File::Path qw(make_path remove_tree);
use File::Spec;
use File::Temp qw(tempdir);
use File::Basename qw(dirname);

our @EXPORT_OK = qw(prepare_assets);

sub file_digest {
	my ($path) = @_;
	open my $fh, '<:raw', $path or die "Cannot read asset $path: $!";
	return Digest::SHA->new(256)->addfile($fh)->hexdigest;
}

# Hash file names and contents, not timestamps, Git revisions or build times.
# Publish one immutable directory so relative CSS/Leaflet/manifest URLs inherit
# its version. Only regular source assets are included, never the output tree.
sub prepare_assets {
	my ($public) = @_;
	$public = File::Spec->rel2abs($public);
	my $static = "$public/static";
	my @files = ('manifest.json');
	for my $dir (qw(css fonts icons js leaflet)) {
		die "Missing asset directory $static/$dir" unless -d "$static/$dir";
		find({ no_chdir => 1, wanted => sub {
			my $path = $File::Find::name;
			die "Unexpected asset symlink $path" if -l $path;
			push @files, File::Spec->abs2rel($path, $static) if -f $path;
		} }, "$static/$dir");
	}
	my $hash = Digest::SHA->new(256);
	my %digests;
	for my $file (sort @files) {
		$digests{$file} = file_digest("$static/$file");
		$hash->add($file, "\0", $digests{$file}, "\0");
	}
	# A changed worker or offline page must also invalidate the PWA cache.
	for my $file (qw(service-worker.js offline.html)) {
		$hash->add("public/$file", "\0", file_digest("$public/$file"), "\0");
	}
	my $version = substr($hash->hexdigest, 0, 20);
	my $root = "$static/_assets";
	my $target = "$root/$version";
	return $version if -d $target;

	# The Docker build runs this already. A source checkout can prepare itself
	# on startup, including concurrent worker startups, without partial trees.
	make_path($root);
	my $temp = tempdir('.build-XXXXXXXX', DIR => $root, CLEANUP => 1);
	for my $file (sort @files) {
		my $dest = "$temp/$file";
		make_path(dirname($dest));
		copy("$static/$file", $dest) or die "Cannot copy asset $file: $!";
		die "Asset changed during preparation: $file" if file_digest($dest) ne $digests{$file};
	}
	chmod 0755, $temp or die "Cannot set asset directory permissions: $!";
	if (!rename($temp, $target)) {
		die "Cannot publish assets to $target: $!" unless -d $target;
		# Another process already published the same complete directory.
		remove_tree($temp);
	}
	return $version;
}

1;
