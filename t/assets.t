#!/usr/bin/env perl
# SPDX-License-Identifier: MIT
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use FindBin;
use JSON::PP qw(decode_json);
use lib "$FindBin::Bin/../lib";
use Travelynx::Helper::Assets qw(prepare_assets);

sub read_bytes {
	my ($file) = @_;
	open my $fh, '<:raw', $file or die "$file: $!";
	local $/;
	return <$fh>;
}
sub write_bytes {
	my ($file, $data) = @_;
	open my $fh, '>:raw', $file or die "$file: $!";
	print {$fh} $data;
	close $fh or die "$file: $!";
}
sub fixture {
	my $public = tempdir(CLEANUP => 1);
	make_path(map { "$public/static/$_" } qw(css fonts icons js leaflet/images));
	write_bytes("$public/static/css/test.css", 'body { color: red }');
	write_bytes("$public/static/fonts/test.woff", "\x00\xFF\x42");
	write_bytes("$public/static/icons/test.png", 'icon');
	write_bytes("$public/static/js/test.js", 'alert(1)');
	write_bytes("$public/static/leaflet/images/test.png", 'map');
	write_bytes("$public/static/manifest.json", '{}');
	write_bytes("$public/offline.html", '<html>Offline</html>');
	write_bytes("$public/service-worker.js", '// Worker');
	return $public;
}

my $public = fixture();
my $version = prepare_assets($public);
like($version, qr/\A[a-f0-9]{20}\z/, 'content hash has expected shape');
is(prepare_assets($public), $version, 'repeat startup uses existing hash');
is(prepare_assets(fixture()), $version, 'hash independent of directory and build');
my $base = "$public/static/_assets/$version";
ok(-d $base && !-l $base, 'published directory is not a symlink');
is(read_bytes("$base/fonts/test.woff"), "\x00\xFF\x42", 'binary asset preserved');
ok(-f "$base/leaflet/images/test.png", 'nested dependency preserved');
ok(!-e "$base/_assets", 'generated directories not copied recursively');
utime(1, 1, "$public/static/css/test.css");
make_path("$public/tmp");
write_bytes("$public/tmp/export.json", 'not a frontend asset');
is(prepare_assets($public), $version, 'mtime and private exports do not affect hash');
write_bytes("$public/static/css/test.css", 'body { color: blue }');
my $changed = prepare_assets($public);
isnt($changed, $version, 'content edit changes version');
is(read_bytes("$base/css/test.css"), 'body { color: red }', 'old version remains immutable');
is(read_bytes("$public/static/_assets/$changed/css/test.css"), 'body { color: blue }', 'new version has new content');
write_bytes("$public/static/fonts/test.woff", 'new font');
my $font_change = prepare_assets($public);
isnt($font_change, $changed, 'font change invalidates all dependent URLs');
rename("$public/static/js/test.js", "$public/static/js/renamed.js") or die $!;
my $renamed = prepare_assets($public);
isnt($renamed, $font_change, 'asset name contributes to hash');
write_bytes("$public/offline.html", '<html>New offline</html>');
my $offline_change = prepare_assets($public);
isnt($offline_change, $renamed, 'offline page change invalidates worker cache');
write_bytes("$public/service-worker.js", '// Updated worker');
isnt(prepare_assets($public), $offline_change, 'worker change invalidates registration URL');

# Verify the real frontend layout, nested references and generated paths.
my $root = "$FindBin::Bin/..";
my $real_hash = prepare_assets("$root/public");
my $real_base = "$root/public/static/_assets/$real_hash";
my $layout = read_bytes("$root/templates/layouts/default.html.ep");
unlike($layout, qr{/static/v\d+/}, 'no old version URLs in the layout');
like($layout, qr{\Q/static/_assets/\E\$av}, 'layout selects generated directory');
like($layout, qr{service-worker\.js\?v=<%= \$av %>}, 'registration uses the same content hash');
my @refs = $layout =~ m{(?:<%=\s*\$asset_base\s*%>|\$\{asset_base\})/([\w./-]+\.(?:png|css|json|js))(?=["'])}g;
push @refs, map { ("js/$_.js", "js/$_.min.js") } qw(travelynx-actions geolocation);
ok(@refs >= 18, 'layout asset references enumerated');
for my $file (@refs) {
	ok(-f "$real_base/$file", "generated $file exists");
}
my $manifest = decode_json(read_bytes("$real_base/manifest.json"));
is($manifest->{start_url}, '/', 'PWA start URL unchanged');
is($manifest->{scope}, '/', 'PWA scope unchanged');
for my $icon (@{$manifest->{icons}}) {
	unlike($icon->{src}, qr{^/}, 'manifest icon URL is relative');
	ok(-f "$real_base/$icon->{src}", 'manifest icon available in hash directory');
}
for my $stylesheet (qw(css/material-icons.css leaflet/leaflet.css)) {
	my $css = read_bytes("$real_base/$stylesheet");
	my ($dir) = $stylesheet =~ m{^(.+)/};
	for my $url ($css =~ m{url\(([^)]+)\)}g) {
		$url =~ s/^["']|["']$//g;
		next if $url =~ /^#/;
		unlike($url, qr{^/}, "$stylesheet dependency is relative");
		ok(-f File::Spec->catfile($real_base, $dir, $url), "$stylesheet dependency $url exists");
	}
}
my $icon_css = read_bytes("$real_base/css/material-icons.css");
like($icon_css, qr{MaterialIcons-Regular\.woff2}, 'icon font uses WOFF2');
unlike($icon_css, qr{\.(?:eot|ttf|svg|woff)(?:[)'"])}, 'legacy icon font fallbacks removed');
is(read_bytes("$real_base/fonts/MaterialIcons-Regular.woff2"),
	read_bytes("$root/public/static/fonts/MaterialIcons-Regular.woff2"),
	'published icon font is byte-identical to source');
my @bundled_fonts = glob("$real_base/fonts/*");
is_deeply([map {s{.*/}{}r} @bundled_fonts], ['MaterialIcons-Regular.woff2'],
	'only the used icon font is bundled');
unlike(read_bytes("$root/public/offline.html"), qr{(?:src|href)=["']/static/}, 'offline page has no external static dependencies');

# Generated files do not affect the version on a subsequent build.
is(prepare_assets("$root/public"), $real_hash, 'real asset hash is stable after generation');
done_testing;
