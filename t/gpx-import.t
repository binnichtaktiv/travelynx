# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;
use Test::More;
use Storable qw(dclone);
use Encode qw(encode);
use lib 'lib';
use Travelynx::Helper::GPXImport qw(parse_gpx match_gpx_stops valid_lonlat resolve_gpx_scope);
use Travelynx::Helper::MapGeometry qw(ride_polyline_indices);

is(resolve_gpx_scope(['full'], 0, 0), 'full', 'complete route selection');
is(resolve_gpx_scope(['partial'], 0, 0), 'partial', 'traveled segment selection');
is(resolve_gpx_scope([], 1, 0), 'full', 'legacy complete route button');
is(resolve_gpx_scope([], 0, 1), 'partial', 'legacy traveled segment button');
is(resolve_gpx_scope([], 0, 0), undef, 'missing scope rejected');
is(resolve_gpx_scope([], 1, 1), undef, 'both legacy buttons rejected');
is(resolve_gpx_scope(['unknown'], 0, 0), undef, 'unknown scope rejected');
is(resolve_gpx_scope([''], 0, 0), undef, 'empty scope rejected');
is(resolve_gpx_scope(['full', 'partial'], 0, 0), undef, 'conflicting scopes rejected');
is(resolve_gpx_scope(['full', 'full'], 0, 0), undef, 'repeated scope rejected');
is(resolve_gpx_scope(['full'], 1, 0), undef, 'mixed radio and legacy button rejected');
is(resolve_gpx_scope(['full'], 0, 1), undef, 'mixed conflicting formats rejected');

my ($a, $b, $c, $d) = (
	['A', 1, {lon => 8, lat => 52}],
	['B', 2, {lon => 8.05, lat => 52}],
	['C', 3, {lon => 8.10, lat => 52}],
	['D', 4, {lon => 8.15, lat => 52}],
);
my $points = [[8,52],[8.025,52],[8.10,52]];
my $original = dclone($points);
my ($pl, $err) = match_gpx_stops($points, [$a,$b,$c]);
is($err, undef, 'matches station along a simplified segment');
is_deeply([map { $_->[2] } grep { defined $_->[2] } @$pl], [1,2,3], 'all markers in order');
is_deeply($points, $original, 'original coordinates unchanged');
is(scalar @$pl, 4, 'interpolates an additional marker');
cmp_ok(abs($pl->[2][0]-8.05), '<', 1e-10, 'interpolated longitude');
is($pl->[2][1], 52, 'interpolated latitude');

($pl, $err) = match_gpx_stops([[8,52],[8.05,52],[8.10,52]], [$a,$b,$c]);
is($err, undef, 'existing point matches');
is(scalar @$pl, 3, 'no duplicate vertex inserted');
is_deeply($pl, [[8,52,1],[8.05,52,2],[8.10,52,3]], 'exact marker positions');

($pl, $err) = match_gpx_stops([[8,52],[8,52],[8.10,52]], [$a,$c]);
is_deeply($pl, [[8,52,1],[8.10,52,3]], 'consecutive identical points deduplicated');
ok(!defined((match_gpx_stops([[8,52],[8,52]], [$a,$a]))[0]), 'zero-length track rejected');
ok(!defined((match_gpx_stops([reverse @$points], [$a,$b,$c]))[0]), 'reverse direction rejected');
ok(!defined((match_gpx_stops($points, [$a,$b,$d]))[0]), 'wrong endpoint rejected');
ok(!defined((match_gpx_stops($points, [$a,['Far',99,{lon=>9,lat=>53}],$c]))[0]), 'remote intermediate stop rejected');
ok(!defined((match_gpx_stops($points, [$a,['Unknown',undef,{}],$c]))[0]), 'missing station rejected gracefully');
ok(!defined((match_gpx_stops([[8,52],[999,52]], [$a,$c]))[0]), 'out-of-range coordinates rejected');
ok(!defined((match_gpx_stops([[8,52],[8.10,52],[8.15,52]], [$a,$c,$b,$d]))[0]),
	'intermediate stops in wrong order rejected');
ok(!valid_lonlat('NaN', 52) && !valid_lonlat(8, 'Inf'), 'nonfinite coordinates rejected');
my @dense = map {[8 + $_ * 0.000001,52]} 0 .. 10_000;
like((match_gpx_stops(\@dense, [$a, ($b) x 301, $c]))[1], qr/zu groß/, 'work is bounded before scanning stop candidates');

# The closest match to B on the entire track can be the second visit.
# The globally ordered solution must still select the earlier visit.
my $loop = [[8,52],[8.05,52.001],[8.10,52],[8.05,52],[8.15,52]];
($pl,$err) = match_gpx_stops($loop, [$a,$b,$c,$b,$d]);
is($err, undef, 'loop with repeated station matched');
is_deeply([map { $_->[2] } grep { defined $_->[2] } @$pl], [1,2,3,2,4], 'repeated occurrence retained');
my @marked_b = grep { defined $_->[2] && $_->[2] == 2 } @$pl;
cmp_ok($marked_b[0][1], '>', $marked_b[1][1], 'earlier, less close visit not lost');
my $partial = (match_gpx_stops([[8.05,52],[8.15,52]], [$b,$d]))[0];
is_deeply(ride_polyline_indices({route=>[$a,$b,$c,$b,$d], polyline=>$partial},3,4),
	[0,1], 'partial track with later repeated stop matches ridden section');
is_deeply(ride_polyline_indices({route=>[$a,$b,$c,$b,$d], polyline=>$pl},3,4),
	[$#$pl-1,$#$pl], 'full repeated-stop track selects second occurrence');

# These cases must be rejected before the XML parser is even loaded.
# They are independent of the installed libxml2 version.
my $dtd = '<!DOCTYPE gpx [<!ENTITY x "8">]><gpx/>';
like((parse_gpx($dtd))[1], qr/DTD/, 'DTD rejected before parser');
like((parse_gpx("\xEF\xBB\xBF" . $dtd))[1], qr/DTD/, 'UTF-8 BOM cannot hide DTD');
like((parse_gpx(encode('UTF-16LE', $dtd)))[1], qr/UTF-8/, 'non-UTF-8 encoding rejected');
like((parse_gpx('<?xml version="1.0" encoding="UTF-7"?><gpx/>'))[1],
	qr/UTF-8/, 'alternate declared encoding rejected');
like((parse_gpx("<gpx>\xFF</gpx>"))[1], qr/UTF-8/, 'invalid UTF-8 rejected');

# XML tests run with the app's normal XML::LibXML dependency. The
# geometric matcher above remains testable without CPAN dependencies.
SKIP: {
	skip 'XML::LibXML not installed', 11 unless eval { require XML::LibXML; 1 };
	my $segment = '<trkseg><trkpt lon="8" lat="52"/><trkpt lon="8.1" lat="52"/></trkseg>';
	my $doc = sub {
		my ($body, $version) = @_;
		$version //= '1/1';
		return qq{<gpx xmlns="http://www.topografix.com/GPX/$version">$body</gpx>};
	};
	is_deeply((parse_gpx($doc->("<trk>$segment</trk>")))[0], [[8,52],[8.1,52]], 'GPX 1.1 coordinates');
	is_deeply((parse_gpx(encode('UTF-8', '<?xml version="1.0" encoding="UTF-8"?>'
		. $doc->("<metadata><name>Fahrt nach Köln</name></metadata><trk>$segment</trk>"))))[0],
		[[8,52],[8.1,52]], 'UTF-8 XML declaration and Unicode text');
	is_deeply((parse_gpx("\xEF\xBB\xBF" . $doc->("<trk>$segment</trk>")))[0],
		[[8,52],[8.1,52]], 'UTF-8 BOM supported');
	is_deeply((parse_gpx($doc->("<trk>$segment</trk>",'1/0')))[0], [[8,52],[8.1,52]], 'GPX 1.0 supported');
	like((parse_gpx($doc->("<trk>$segment</trk><trk>$segment</trk>")))[1], qr/mehrere/, 'multiple tracks rejected');
	like((parse_gpx($doc->("<trk>$segment$segment</trk>")))[1], qr/mehrere/, 'multiple nonempty segments rejected');
	ok((parse_gpx($doc->("<trk><trkseg/>$segment</trk>")))[0], 'empty segments ignored');
	ok(!defined((parse_gpx($doc->('<trk><trkseg><trkpt lon="8" lat="52"/></trkseg></trk>')))[0]), 'one point rejected');
	ok(!defined((parse_gpx($doc->('<trk><trkseg><trkpt lon="NaN" lat="52"/><trkpt lon="8" lat="52"/></trkseg></trk>')))[0]), 'invalid point rejected');
	ok(!defined((parse_gpx('<gpx>'))[0]), 'invalid XML rejected');
	ok(!defined((parse_gpx('<!DOCTYPE gpx [<!ENTITY x "8">]>' . $doc->("<trk>$segment</trk>")))[0]), 'DTD rejected');
}
done_testing;
