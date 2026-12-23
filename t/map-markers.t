# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;
use Test::More;
use JSON::PP ();
use Storable qw(dclone);
use Travelynx::Helper::MapGeometry qw(journey_map_stops ride_polyline_indices map_script_json valid_latlon track_state);

# Synthetic geometry; names are public example station labels.
my $j = {
	from_name => 'Dortmund', to_name => 'Essen',
	from_latlon => [51.51, 7.46], to_latlon => [51.45, 7.01],
	route => [
		['Before', 1, {lat=>51.53, lon=>7.5}],
		['Dortmund', 2, {lat=>51.51, lon=>7.46}],
		['Bochum', 3, {lat=>51.48, lon=>7.22}],
		['Essen', 4, {lat=>51.45, lon=>7.01}],
		['After', 5, {lat=>51.42, lon=>6.9}],
	],
	polyline => [
		[7.5,51.53,1], [7.46,51.51,2], [7.46,51.51], [7.47,51.51],
		[7.24,51.49], [7.221,51.481,3], [7.01,51.45,4], [6.9,51.42,5],
	],
};
my $original = dclone($j);
my ($a,$b) = @{ride_polyline_indices($j,1,3)};
my @track = @{$j->{polyline}}[$a..$b];
my $markers = journey_map_stops($j,1,3,\@track);
is_deeply([map {$_->{kind}} @$markers], [qw(start end stop)], 'only ridden endpoints and intermediate stops');
is_deeply([map {$_->{name}} @$markers], [qw(Dortmund Essen Bochum)], 'names match the journey, not the full train route');
is_deeply($markers->[2]{latlon}, [51.481,7.221], 'matched stop lies on the track');
cmp_ok(abs($markers->[0]{bearing}-90), '<', .001, 'arrow follows the eastbound first track section, not destination bearing');
is_deeply($j, $original, 'does not mutate journey');

my @reverse = reverse @track;
my $r = {%$j, from_name=>$j->{to_name}, to_name=>$j->{from_name},
	from_latlon=>$j->{to_latlon}, to_latlon=>$j->{from_latlon},
	route=>[reverse @{$j->{route}}]};
my $rev = journey_map_stops($r,1,3,\@reverse);
cmp_ok($rev->[0]{bearing}, '>', 0, 'return journey points along its own departure section');
is_deeply($rev->[0]{latlon}, [51.45,7.01], 'return starts at the other end');

my @virtual = (@track[0..2], [7.35,51.495,42], @track[3..$#track]);
my $via = journey_map_stops($j,1,3,\@virtual);
is_deeply([map {$_->{name}} @$via], [qw(Dortmund Essen Bochum)], 'unlisted correction waypoint never appears as stop');
is_deeply($via->[2]{latlon}, [51.48,7.22], 'station coordinates if backend markers do not match');

my $beeline = journey_map_stops($j,1,3);
cmp_ok($beeline->[0]{bearing}, '<', 0, 'beeline takes direction from first intermediate stop');
is_deeply($beeline->[2]{latlon}, [51.48,7.22], 'beeline stop uses station coordinates');

my $ring = {%$j, to_name=>'Dortmund', to_latlon=>$j->{from_latlon},
	route => [$j->{route}[1],$j->{route}[2],$j->{route}[1]],
	polyline => [[7.46,51.51,2],[7.221,51.481,3],[7.461,51.511,2]]};
my $loop = journey_map_stops($ring,0,2,$ring->{polyline});
is_deeply([map {$_->{latlon}} @$loop], [[51.51,7.46],[51.511,7.461],[51.481,7.221]], 'loop preserves separate boarding and alighting occurrences');

my $cancel = dclone($j);
$cancel->{route}[2][2]{isCancelled} = 1;
is(scalar @{journey_map_stops($cancel,1,3)}, 2, 'cancelled intermediate stop not rendered');
my $missing = dclone($j);
$missing->{route}[2][2] = {};
is(scalar @{journey_map_stops($missing,1,3)}, 2, 'missing coordinate skipped');
my $live = {dep_name=>'Dortmund', dep_latlon=>[51.51,7.46]};
is_deeply(journey_map_stops($live,undef,undef),
	[{kind=>'start', name=>'Dortmund', latlon=>[51.51,7.46], bearing=>undef}], 'unknown destination not invented');
ok(valid_latlon([0,0]), 'zero latitude and longitude valid');
ok(!valid_latlon([undef,0]) && !valid_latlon([91,0]) && !valid_latlon(['NaN',0]), 'invalid coordinates rejected');

my $name = "Köln & <\/script> 'Hbf'";
my $encoded = map_script_json([$name]);
unlike($encoded, qr/[<>&]/, 'embedded JSON cannot close script');
is_deeply(JSON::PP->new->decode($encoded), [$name], 'station names round trip without HTML escaping');
is(track_state($j,1,3), 'usable', 'full track usable');
is(track_state({%$j, polyline=>\@track},1,3), 'usable', 'ridden-only track usable');
is(track_state({%$j, polyline=>[]},1,3), 'missing', 'empty geometry absent');
is(track_state({%$j, polyline=>{}},1,3), 'incompatible', 'malformed geometry protected');
is(track_state({%$j, polyline=>[[8,52,2],[9,53,99]]},1,3), 'incompatible', 'wrong endpoint rejected');
is(track_state({%$j, polyline=>[[8,52,2],[8,52,3],[8,52,4]]},1,3), 'incompatible', 'zero-length track unusable');
is(track_state({%$j, polyline=>[[8,92,2],[9,53,4]]},1,3), 'incompatible', 'invalid coordinates rejected');
done_testing;
