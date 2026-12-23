# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;
use Test::More;
use Time::Local qw(timegm);
use Encode qw(encode_utf8);
use Storable qw(dclone);
use lib 'lib';
use Travelynx::Helper::GPXExport qw(prepare_gpx prepare_daily_gpx);
use Travelynx::Helper::JourneyEdit qw(route_indexes);

# The production model already provides local DateTime instances.
{
	package Local::DepartureDate;
	sub new { bless { date => $_[1] }, $_[0] }
	sub strftime { $_[0]{date} }
}

my $start = timegm(0, 3, 14, 10, 1, 2024);
my $end = timegm(0, 17, 16, 10, 1, 2024);
my $date = Local::DepartureDate->new('10.02.2024');
# Synthetic geometry and travel times; public station names are example labels.
my %ride = (
	type => 'NX', line => 'RE3', no => 12345, from_name => 'Dortmund Hbf', to_name => 'Essen Hbf',
	from_eva => 20, to_eva => 40,
	rt_dep_ts => $start, rt_arr_ts => $end, rt_departure => $date,
	sched_dep_ts => $start - 420, sched_arr_ts => $end - 120, sched_departure => $date,
	route_dep_index => 1, route_arr_index => 3,
	route => [
		['Before', 10, {lat => 51.53, lon => 7.5}],
		['Dortmund Hbf', 20, {lat => 51.51, lon => 7.46}],
		['Bochum Hbf', 30, {lat => 51.48, lon => 7.22}],
		['Essen Hbf', 40, {lat => 51.45, lon => 7.01}],
		['After', 50, {lat => 51.42, lon => 6.9}],
	],
	polyline => [
		[7.5,51.53,10], [7.46,51.51,20], [7.34,51.495], [7.22,51.48,30],
		[7.10,51.47], [7.01,51.45,40], [6.9,51.42,50],
	],
);
my $original = dclone(\%ride);
my ($gpx, $error) = prepare_gpx(\%ride);
is($error, undef, 'valid timed track');
is_deeply([map { [@$_[0,1]] } @{$gpx->{polyline}}],
	[map { [@$_[0,1]] } @{$ride{polyline}}[1,3,4,5]], 'only thinned ridden geometry in original lon/lat order');
is($gpx->{polyline}[0][3], '2024-02-10T14:03:00Z', 'actual departure in UTC');
is($gpx->{polyline}[-1][3], '2024-02-10T16:17:00Z', 'actual arrival in UTC');
is_deeply(\%ride, $original, 'export does not mutate stored geometry or route');
is($gpx->{disposition}, q{attachment; filename="RE 3 - Dortmund Hbf - Essen Hbf - 10.02.2024.gpx"; filename*=UTF-8''RE%203%20-%20Dortmund%20Hbf%20-%20Essen%20Hbf%20-%2010.02.2024.gpx}, 'descriptive attachment filename');
is($gpx->{name}, 'RE 3: Dortmund Hbf → Essen Hbf', 'public line also used inside GPX');
for my $case (
	['NX', 'RE 3', 12345, 'RE 3'],
	['NX', 'RB61', 90001, 'RB 61'],
	['RE', '70', 12345, 'RE 70'],
	['S', 'S1', 12345, 'S 1'],
	['rail', 'RE3', 12345, 'RE 3'],
	['ICE', '10', 123, 'ICE 123'],
	['IC', undef, 2034, 'IC 2034'],
	['ICE', undef, 'ICE 123', 'ICE 123'],
	['RE', undef, 67, 'RE 67'],
	['NX', '3', 12345, 'Linie 3'],
	['NX', ' ', 12345, 'NX 12345'],
) {
	my ($type, $line, $number, $label) = @$case;
	my ($export) = prepare_gpx({%ride, type => $type, line => $line, no => $number});
	like($export->{disposition}, qr/filename="\Q$label\E - /, "$label filename");
	is($export->{name}, "$label: Dortmund Hbf → Essen Hbf", "$label GPX label");
}
like($gpx->{description}, qr/not GPS measurements/, 'interpolated timestamps disclosed');

my %partial = (%ride, polyline => [@{$ride{polyline}}[1..5]]);
is_deeply((prepare_gpx(\%partial))[0]{polyline}, $gpx->{polyline}, 'partial GPX upload matched');
my %extra = (%ride, polyline => [@{$ride{polyline}}[0..1], [7.45,51.51,999], @{$ride{polyline}}[2..6]]);
is(scalar @{(prepare_gpx(\%extra))[0]{polyline}}, 6, 'extra backend markers with unambiguous endpoints accepted');

my %ring = (%ride, route_dep_index => 2, route_arr_index => 4,
	route => [@{$ride{route}}[1,2,1,2,3]],
	polyline => [[7.46,51.51,20], [7.22,51.48,30], [7.46,51.51,20],
		[7.34,51.495], [7.22,51.48,30], [7.01,51.45,40]]);
is_deeply([map { [@$_[0,1]] } @{(prepare_gpx(\%ring))[0]{polyline}}],
	[[7.46,51.51],[7.22,51.48],[7.01,51.45]],
	'second occurrence in ring route selected');
my %ambiguous = (%ring, polyline => [[7.46,51.51,20], [7.45,51.51,999], [7.01,51.45,40]]);
ok(!(prepare_gpx(\%ambiguous))[0], 'do not guess occurrence when track markers are ambiguous');

my %fallback = (%ride, polyline => undef);
my $fallback = (prepare_gpx(\%fallback))[0];
is(scalar @{$fallback->{polyline}}, 3, 'station-only fallback restricted to ridden route');
like($fallback->{description}, qr/station coordinates only/, 'station-only route explicitly marked');
my %planned = (%ride, rt_arr_ts => 0);
is((prepare_gpx(\%planned))[0]{polyline}[0][3], '2024-02-10T13:56:00Z', 'fallback uses complete planned time pair');
like((prepare_gpx(\%planned))[0]{description}, qr/Time basis: planned\./, 'fallback time basis disclosed');
my $invalid_real = {%ride, rt_dep_ts => $end, rt_arr_ts => $start};
is_deeply((prepare_gpx($invalid_real))[0]{polyline}, (prepare_gpx(\%planned))[0]{polyline},
	'reversed actual pair uses the same complete planned fallback');
like((prepare_gpx({%ride, user_data => {time_quality => 'estimated'}}))[0]{description},
	qr/Time basis: estimated\./, 'estimated journey times disclosed');
ok(!(prepare_gpx({%planned, sched_arr_ts => 0}))[0], 'missing arrival rejected');
ok(!(prepare_gpx({%ride, cancelled => 1}))[0], 'cancelled journey not fabricated as location history');
ok(!(prepare_gpx({%ride, route_dep_index => -1}))[0], 'unmatched route not exported');
ok(!(prepare_gpx({%ride, polyline => [[8,51], [9,52]]}))[0], 'unmatched polyline does not silently export wrong journey');
ok(!(prepare_gpx({%ride, polyline => [[7.46,51.51,20], [500,51.48,30], [7.01,51.45,40]]}))[0], 'invalid coordinate rejected');

# Node density is unrelated to distance. At the equator the midpoint
# one-quarter of the way along the line gets one-quarter of the time.
my %distance = (%ride, rt_dep_ts => $start, rt_arr_ts => $start+100,
	polyline => [[0,0,20], [1,0,30], [4,0,40]]);
is((prepare_gpx(\%distance))[0]{polyline}[1][3], '2024-02-10T14:03:25Z', 'distance weighted, not point-count weighted');
my %cluster = (%distance, rt_arr_ts => $start+3,
	polyline => [[0,0,20], [0.00001,0,30], [0.00002,0.0002], [1,0,40]]);
is_deeply([map { $_->[3] } @{(prepare_gpx(\%cluster))[0]{polyline}}],
	[map { "2024-02-10T14:03:0${_}Z" } 0..3], 'clustered points receive unique increasing seconds');
my %dense = (%distance, rt_arr_ts => $start+2,
	polyline => [[0,0,20], [0.1,0], [0.2,0,30], [0.3,0], [1,0,40]]);
my $dense = (prepare_gpx(\%dense))[0];
is_deeply([map { [@$_[0,1]] } @{$dense->{polyline}}], [[0,0],[0.2,0],[1,0]], 'RDP removes redundant points and retains station markers even for short journeys');
like($dense->{description}, qr/RDP tolerance 10 m: 5 -> 3 points; length 111\.195 -> 111\.195 km/, 'point count and length included in description');
is($dense->{polyline}[-1][3], '2024-02-10T14:03:02Z', 'dense export does not extend the journey');

# Known stop times anchor the journey, including actual dwell time.
my $timed = dclone(\%distance);
$timed->{route}[2][2]{rt_arr} = $start + 10;
$timed->{route}[2][2]{rt_dep} = $start + 20;
my $timed_original = dclone($timed);
my ($anchored, $anchor_error) = prepare_gpx($timed);
is($anchor_error, undef, 'known intermediate times exported');
is_deeply([map { $_->[3] } @{$anchored->{polyline}}],
	['2024-02-10T14:03:00Z','2024-02-10T14:03:10Z','2024-02-10T14:03:20Z','2024-02-10T14:04:40Z'],
	'arrival and departure at the station are exact, not distance averages');
is_deeply($anchored->{polyline}[1], [1,0,30,'2024-02-10T14:03:10Z'],
	'arrival at station marker');
is_deeply($anchored->{polyline}[2], [1,0,30,'2024-02-10T14:03:20Z'],
	'departure remains at the same station coordinate');
like($anchored->{description}, qr/Intermediate time anchors: 1; unusable timed stops: 0/, 'anchor coverage');
is_deeply($timed, $timed_original, 'dwell export leaves input unchanged');

my $only_arr = dclone($timed);
delete $only_arr->{route}[2][2]{rt_dep};
my ($one_anchor) = prepare_gpx($only_arr);
is(scalar @{$one_anchor->{polyline}}, 3, 'a single known stop time does not invent a dwell');
is($one_anchor->{polyline}[1][3], '2024-02-10T14:03:10Z', 'arrival-only anchor');
my $only_dep = dclone($timed);
delete $only_dep->{route}[2][2]{rt_arr};
is((prepare_gpx($only_dep))[0]{polyline}[1][3], '2024-02-10T14:03:20Z', 'departure-only anchor');
my $wrong_order = dclone($timed);
$wrong_order->{route}[2][2]{rt_dep} = $start + 1;
is_deeply((prepare_gpx($wrong_order))[0]{polyline}, (prepare_gpx(\%distance))[0]{polyline},
	'reversed dwell ignored instead of shifting endpoint times');
like((prepare_gpx($wrong_order))[0]{description}, qr/unusable timed stops: 1/, 'invalid anchor disclosed');
my $outside = dclone($timed);
$outside->{route}[2][2]{rt_arr} = $start - 1;
is_deeply((prepare_gpx($outside))[0]{polyline}, (prepare_gpx(\%distance))[0]{polyline},
	'stale time outside ride ignored');
my $cancelled_stop = dclone($timed);
$cancelled_stop->{route}[2][2]{isCancelled} = 1;
is_deeply((prepare_gpx($cancelled_stop))[0]{polyline}, (prepare_gpx(\%distance))[0]{polyline},
	'cancelled station times ignored');

my $mixed = dclone(\%distance);
$mixed->{route}[2][2]{sched_arr} = $start + 10;
$mixed->{route}[2][2]{sched_dep} = $start + 20;
is_deeply((prepare_gpx($mixed))[0]{polyline}, (prepare_gpx(\%distance))[0]{polyline},
	'planned intermediate times do not masquerade as actual');
$mixed->{rt_arr_ts} = 0;
$mixed->{sched_dep_ts} = $start;
$mixed->{sched_arr_ts} = $start + 100;
$mixed->{route}[2][2]{rt_arr} = $start + 70;
is_deeply((prepare_gpx($mixed))[0]{polyline}, $anchored->{polyline},
	'planned interval uses planned stop anchors, not actual times');
$mixed->{rt_arr_ts} = $start + 100;
$mixed->{user_data} = {time_quality => 'timetable'};
is_deeply((prepare_gpx($mixed))[0]{polyline}, $anchored->{polyline},
	'copied timetable endpoint pair uses planned stop times');

my $tight = dclone(\%cluster);
$tight->{route}[2][2]{rt_arr} = $start + 2;
$tight->{route}[2][2]{rt_dep} = $start + 2;
is_deeply((prepare_gpx($tight))[0]{polyline}, (prepare_gpx(\%cluster))[0]{polyline},
	'impossible local timing leaves strict timestamps and geometry intact');
my $extra_timed = dclone(\%extra);
$extra_timed->{route}[2][2]{rt_arr} = $start + 360;
is((grep { $_->[2] && $_->[2] == 30 } @{(prepare_gpx($extra_timed))[0]{polyline}})[0][3],
	'2024-02-10T14:09:00Z', 'unambiguous marker in track with extra backend stops anchored');
my $ring_timed = dclone(\%ring);
$ring_timed->{route}[1] = dclone($ring_timed->{route}[1]);
$ring_timed->{route}[1][2]{rt_arr} = $start + 30;
$ring_timed->{route}[3][2]{rt_arr} = $start + 300;
is((prepare_gpx($ring_timed))[0]{polyline}[1][3], '2024-02-10T14:08:00Z',
	'second occurrence in ridden ring has its own time');

my $multiple = dclone(\%distance);
$multiple->{route} = [
	['A',20,{}], ['B',30,{rt_arr=>$start+10,rt_dep=>$start+20}],
	['C',35,{rt_arr=>$start+60,rt_dep=>$start+70}], ['D',40,{}],
];
$multiple->{route_dep_index} = 0;
$multiple->{route_arr_index} = 3;
$multiple->{polyline} = [[0,0,20], [1,0,30], [2,0.1], [3,0,35], [4,0,40]];
my ($multi) = prepare_gpx($multiple);
is_deeply([map {$_->[3]} @{$multi->{polyline}}],
	['2024-02-10T14:03:00Z','2024-02-10T14:03:10Z','2024-02-10T14:03:20Z',
	'2024-02-10T14:03:40Z','2024-02-10T14:04:00Z','2024-02-10T14:04:10Z','2024-02-10T14:04:40Z'],
	'interpolation occurs within the correct leg, including both dwell intervals');
$multiple->{polyline} = [[0,0,20], [1,0,35], [3,0,30], [4,0,40]];
my ($conflict) = prepare_gpx($multiple);
like($conflict->{description}, qr/Intermediate time anchors: 0; unusable timed stops: 2/,
	'contradictory marker order is not used for time anchors');
# RDP matches the standalone script's local projection. Convert metre
# fixtures at the equator to lon/lat, then test the exact 10 m decision,
# clamping the perpendicular projection to the finite line segment.
my $degrees_per_metre = 180 / (atan2(0,-1) * 6_371_000);
sub xy {
	my ($x, $y, @marker) = @_;
	return [$x * $degrees_per_metre, $y * $degrees_per_metre, @marker];
}
sub thin { Travelynx::Helper::GPXExport::_thin($_[0]) }

my $straight = [map { xy($_, 0) } 0 .. 1000];
is_deeply(thin($straight), [$straight->[0], $straight->[-1]], '1001 collinear points become two');
my $below = [xy(0,0), xy(50,9.9), xy(100,0)];
my $above = [xy(0,0), xy(50,10.1), xy(100,0)];
is_deeply(thin($below), [$below->[0], $below->[-1]], '9.9 m perpendicular deviation removed');
is_deeply(thin($above), $above, '10.1 m perpendicular deviation retained');
my $overshoot = [xy(0,0), xy(100,0), xy(30,0)];
is_deeply(thin($overshoot), $overshoot, 'collinear point beyond segment endpoint retained');
my $tiny_loop = [xy(0,0), xy(4,0), xy(0,0)];
is_deeply(thin($tiny_loop), $tiny_loop, 'small nonzero loop not collapsed to zero distance');
my $loop = [xy(0,0), xy(40,0), xy(40,40), xy(0,40), xy(0,0)];
is_deeply(thin($loop), $loop, 'closed curve retains meaningful corners');
my $markers = [xy(0,0,20), xy(25,0), xy(50,0,30), xy(75,0), xy(100,0,40)];
is_deeply(thin($markers), [@$markers[0,2,4]], 'station markers on a straight line are retained');
my $high_lat = [[8,60],[8 + 18*$degrees_per_metre,60.0005],[8,60.001]];
is_deeply(thin($high_lat), [$high_lat->[0],$high_lat->[-1]], 'longitude metres corrected for latitude');
my $high_bend = [[8,60],[8 + 22*$degrees_per_metre,60.0005],[8,60.001]];
is_deeply(thin($high_bend), $high_bend, 'longitude deviation above 10 m at latitude 60 retained');
my $dateline = [[179.999,0],[180,0],[-179.999,0]];
is_deeply(thin($dateline), [$dateline->[0],$dateline->[-1]], 'short collinear antimeridian crossing simplified');

# A synthetic right-angle rail bend with small deviations on each leg:
# both the shape and the passenger stop at each endpoint remain intact.
my $corner = [xy(0,0,20), xy(50,5), xy(100,0), xy(95,50), xy(100,100,30),
	xy(100,150), xy(100,200,40)];
my ($corner_export) = prepare_gpx({%ride, polyline => $corner});
is_deeply([map { [@$_[0..2]] } @{$corner_export->{polyline}}],
	[map { [@$_[0..2]] } @$corner[0,2,4,6]], 'curved ride retains corner and station markers only');
like($corner_export->{description}, qr/7 -> 4 points; length 0\.301 -> 0\.300 km \(change -0\.331%\)/,
	'actual original and simplified lengths and percentage change reported');
is($corner_export->{polyline}[0][3], $gpx->{polyline}[0][3], 'departure unchanged after thinning');
is($corner_export->{polyline}[-1][3], $gpx->{polyline}[-1][3], 'arrival unchanged after thinning');

# If a very short duration cannot represent the 10 m track at distinct
# seconds, reject rather than silently breaking the geometry tolerance.
my ($impossible, $short_error) = prepare_gpx({%cluster, rt_arr_ts => $start+2});
ok(!$impossible, 'insufficient timestamps do not force further geometry loss');
like($short_error, qr/too many track points/, 'short duration has actionable error');

# Large straight line should be processed without recursion or excessive
# memory; test the output, not a hardware-dependent timing threshold.
my $large = [map { xy($_, 0) } 0 .. 20_000];
is_deeply(thin($large), [$large->[0],$large->[-1]], '20001-point dense straight line reduces to endpoints');


my %overnight = (%ride, rt_dep_ts => timegm(0,55,22,10,1,2024),
	rt_arr_ts => timegm(0,15,23,10,1,2024), rt_departure => $date);
is((prepare_gpx(\%overnight))[0]{polyline}[-1][3], '2024-02-10T23:15:00Z', 'local midnight crossed in UTC time');
my %dst = (%ride, rt_dep_ts => timegm(0,45,0,29,2,2026),
	rt_arr_ts => timegm(0,15,1,29,2,2026), rt_departure => Local::DepartureDate->new('29.03.2026'));
is((prepare_gpx(\%dst))[0]{polyline}[-1][3], '2026-03-29T01:15:00Z', 'DST transition stays UTC');
like((prepare_gpx(\%dst))[0]{disposition}, qr/29\.03\.2026\.gpx/, 'filename uses local date from departure');
my %unicode = (%ride, type => 'ICE', line => undef, no => 123, from_name => "Köln/Deutz\r\nInjected: \"evil\"", to_name => 'München Hbf／＂');
my $header = (prepare_gpx(\%unicode))[0]{disposition};
unlike($header, qr/[\r\n]/, 'no HTTP header injection');
like($header, qr/filename="ICE 123 - Koln Deutz Injected evil - Munchen Hbf - 10\.02\.2024\.gpx"/, 'safe ASCII fallback, including normalization of fullwidth punctuation');
like($header, qr/K%C3%B6ln%20Deutz/, 'Unicode filename encoded using UTF-8');
like($header, qr/M%C3%BCnchen/, 'Unicode destination preserved');
my $long_header = (prepare_gpx({%ride, from_name => 'ö' x 300, to_name => 'ä' x 300}))[0]{disposition};
my ($encoded) = $long_header =~ /filename\*=UTF-8''(.*)/;
$encoded =~ s/%([0-9A-F]{2})/chr(hex($1))/ge;
ok(length($encoded) <= 255, 'long UTF-8 filenames fit filesystem length limit');
eval { Encode::decode('UTF-8', $encoded, Encode::FB_CROAK()) };
is($@, '', 'filename truncation never cuts a UTF-8 character');

# Daily export must not flatten tracks: each ride retains exactly the
# same points and timestamps as its individual GPX export.
my %morning = (%ride, id => 2, line => 'RE6', rt_dep_ts => $start - 7200,
	rt_arr_ts => $start - 3600);
my %later = (%ride, id => 4, line => 'RE8', rt_dep_ts => $end + 1200,
	rt_arr_ts => $end + 2400);
my %cancelled = (%ride, id => 5, cancelled => 1);
my $daily_input = [\%later, \%ride, \%cancelled, \%morning];
my $daily_original = dclone($daily_input);
my ($daily, $daily_error) = prepare_daily_gpx($daily_input, $date);
is($daily_error, undef, 'daily export succeeds');
is_deeply($daily->{tracks}, [map { (prepare_gpx($_))[0] } (\%morning, \%ride, \%later)],
	'all non-cancelled rides sorted by time, with individual tracks unchanged');
is($daily->{disposition}, q{attachment; filename="Fahrten - 10.02.2024.gpx"; filename*=UTF-8''Fahrten%20-%2010.02.2024.gpx}, 'day filename uses local departure date');
is($daily->{tracks}[0]{polyline}[-1][3], '2024-02-10T13:03:00Z', 'first ride ends at original time');
is($daily->{tracks}[1]{polyline}[0][3], '2024-02-10T14:03:00Z', 'transfer gap retained');
is_deeply($daily_input, $daily_original, 'daily export does not modify inputs');
my ($night_day) = prepare_daily_gpx([\%overnight, \%ride], $date);
is($night_day->{tracks}[-1]{polyline}[-1][3], '2024-02-10T23:15:00Z', 'overnight ride exported in full on departure day');
my ($planned_day) = prepare_daily_gpx([\%ride, \%planned], $date);
is($planned_day->{tracks}[0]{polyline}[0][3], '2024-02-10T13:56:00Z',
	'day ordering follows exported times, including timetable fallback');
my ($one_day) = prepare_daily_gpx([\%ride], $date);
is_deeply($one_day->{tracks}, [$gpx], 'a day with one journey equals its single export');
ok(!(prepare_daily_gpx([], $date))[0], 'empty day is not an empty GPX');
ok(!(prepare_daily_gpx([\%cancelled], $date))[0], 'cancelled-only day is not an empty GPX');
my ($bad_day, $bad_error) = prepare_daily_gpx(
	[\%ride, {%planned, id => 99, sched_arr_ts => 0}], $date);
ok(!$bad_day, 'invalid ride prevents a misleading partial daily download');
like($bad_error, qr/Fahrt #99.*valid departure and arrival times/, 'day error identifies the failed journey');
my ($same_start) = prepare_daily_gpx([{%ride, line => 'RE6'}, \%ride], $date);
like($same_start->{tracks}[0]{name}, qr/^RE 6:/, 'ties retain original order without changing times');

# Exercise the real HTTP controller, content negotiation and GPX template
# without a database when full application dependencies are installed.
SKIP: {
	skip 'Full application dependencies unavailable (HTTP/XML test)', 1
		unless eval { require Mojolicious; require Test::Mojo;
			require XML::LibXML; 1 };
	require Travelynx::Controller::Traveling;
	subtest 'HTTP and GPX XML' => sub {
		my $app = Mojolicious->new;
		my $fake_journeys = bless {ride => \%ride, rides => $daily_input}, 'Local::Journeys';
		$app->renderer->paths(['templates']);
		$app->defaults(version => 'test');
		$app->types->type(gpx => 'application/gpx+xml; charset=utf-8');
		$app->helper(current_user => sub { {id => 7} });
		require Travelynx::Helper::Locales;
		my $handle = Travelynx::Helper::Locales::select_handle('de-DE');
		$app->helper(L => sub { shift; $handle->maketext(@_) });
		$app->helper(journeys => sub { $fake_journeys });
		$app->routes->get('/polyline/:id' => [format => ['gpx','json']])->to(
			format => undef, polyline_export => 1, cb => sub {
				Travelynx::Controller::Traveling::journey_details(shift);
			});
		$app->routes->get('/history/day/:date' => [format => ['gpx']])->to(
			format => undef, cb => sub {
				Travelynx::Controller::Traveling::daily_gpx(shift);
			})->name('daily_gpx');
		my $t = Test::Mojo->new($app);
		$t->get_ok('/polyline/42.gpx')->status_is(200)
			->header_like('Content-Type' => qr{application/gpx\+xml})
			->header_is('Content-Disposition' => $gpx->{disposition});
		my $xml = XML::LibXML->load_xml(string => $t->tx->res->body);
		my $xpath = XML::LibXML::XPathContext->new($xml);
		$xpath->registerNs('g', 'http://www.topografix.com/GPX/1/1');
		my @points = $xpath->findnodes('/g:gpx/g:trk/g:trkseg/g:trkpt');
		is(scalar @points, 4, 'thinned GPX track points parsed');
		like($xpath->findvalue('/g:gpx/g:trk/g:desc'), qr/RDP tolerance 10 m: 5 -> 4 points/, 'GPX contains thinning statistics');
		is($points[0]->getAttribute('lat'), '51.51', 'latitude preserved');
		is($points[0]->getAttribute('lon'), '7.46', 'longitude preserved');
		is_deeply([map { $xpath->findvalue('g:time', $_) } @points],
			[map { $_->[3] } @{$gpx->{polyline}}], 'every GPX point has expected time');
		$t->get_ok('/polyline/42.json')->status_is(200)->header_unlike('Content-Type' => qr/gpx/);
		is_deeply($t->tx->res->json, $ride{polyline}, 'JSON still exports entire stored geometry');
		$t->get_ok('/history/day/2024-02-10.gpx')->status_is(200)
			->header_like('Content-Type' => qr{application/gpx\+xml})
			->header_is('Content-Disposition' => $daily->{disposition})
			->header_is('Cache-Control' => 'private, no-store');
		my $query = $fake_journeys->{query};
		is($query->{uid}, 7, 'day export restricted to logged-in user');
		ok($query->{verbose} && $query->{with_polyline} && $query->{with_datetime},
			'day export fetches geometry and ridden indices');
		is($query->{after}->iso8601, '2024-02-10T00:00:00', 'local day starts at midnight');
		is($query->{until}->iso8601, '2024-02-11T00:00:00', 'day ends at next local midnight');
		my $day_xml = XML::LibXML->load_xml(string => $t->tx->res->body);
		my $day_xpath = XML::LibXML::XPathContext->new($day_xml);
		$day_xpath->registerNs('g', 'http://www.topografix.com/GPX/1/1');
		my @tracks = $day_xpath->findnodes('/g:gpx/g:trk');
		is(scalar @tracks, 3, 'one separate track per non-cancelled ride');
		is_deeply([map { $day_xpath->findvalue('g:name', $_) } @tracks],
			[map { $_->{name} } @{$daily->{tracks}}], 'track names are chronologically ordered');
		for my $i (0 .. $#tracks) {
			my @segments = $day_xpath->findnodes('g:trkseg', $tracks[$i]);
			is(scalar @segments, 1, 'each journey has its own segment');
			is_deeply([map { $day_xpath->findvalue('g:time', $_) }
				$day_xpath->findnodes('g:trkpt', $segments[0])],
				[map { $_->[3] } @{$daily->{tracks}[$i]{polyline}}], 'all journey timestamps preserved');
		}
		$fake_journeys->{rides} = [\%ride, \%fallback];
		$t->get_ok('/history/day/2024-02-10.gpx')->status_is(200)
			->content_like(qr{der Streckenverlauf})
			->element_exists('a[href="/history/day/2024-02-10.gpx?allow_station_only=1"]')
			->header_unlike('Content-Type' => qr/gpx/);
		$t->get_ok('/history/day/2024-02-10.gpx?allow_station_only=1')->status_is(200)
			->header_like('Content-Type' => qr{application/gpx\+xml})
			->header_is('Cache-Control' => 'private, no-store');
		my $fallback_xml = XML::LibXML->load_xml(string => $t->tx->res->body);
		my $fallback_xpath = XML::LibXML::XPathContext->new($fallback_xml);
		$fallback_xpath->registerNs('g', 'http://www.topografix.com/GPX/1/1');
		my @fallback_tracks = $fallback_xpath->findnodes('/g:gpx/g:trk');
		is(scalar @fallback_tracks, 2,
			'confirmed station-only GPX retains both rides');

		$t->get_ok('/history/day/2026-02-30.gpx')->status_is(404);
		$t->get_ok('/history/day/invalid.gpx')->status_is(404);
		$fake_journeys->{rides} = [];
		$t->get_ok('/history/day/2026-03-29.gpx')->status_is(404);
		is($fake_journeys->{query}{until}->epoch - $fake_journeys->{query}{after}->epoch,
			23 * 3600, 'spring DST day queried as 23 hours');
		$t->get_ok('/history/day/2026-10-25.gpx')->status_is(404);
		is($fake_journeys->{query}{until}->epoch - $fake_journeys->{query}{after}->epoch,
			25 * 3600, 'autumn DST day queried as 25 hours');
		$fake_journeys->{rides} = [{%planned, id => 99, sched_arr_ts => 0}];
		$t->get_ok('/history/day/2024-02-10.gpx')->status_is(422)
			->content_like(qr/Fahrt #99/)
			->header_is('Cache-Control' => 'private, no-store');

	};
}
{
	package Local::Journeys;
	sub get_single { $_[0]{ride} }
	# The daily export now asks the journey model to classify the track.
	# Use the same pure occurrence matcher as the production model.
	sub get_route_indexes { main::route_indexes($_[1]) }
	sub get {
		my ($self, %query) = @_;
		$self->{query} = \%query;
		return @{$self->{rides}};
	}
}
done_testing();
