#!/usr/bin/env perl
# SPDX-License-Identifier: MIT
use Mojo::Base -strict;
use utf8;
use Test::More;
use Test::Mojo;
use Mojolicious::Lite;
use DateTime;
use FindBin;
use Travelynx::Helper::Locales;

app->renderer->paths(["$FindBin::Bin/../templates"]);
helper L => sub {
	my ($c, $key) = @_;
	return Travelynx::Helper::Locales::select_handle($c->param('lang') // 'de-DE')->maketext($key);
};

# Use public example station labels, not real travel records. Render the
# production list template without a database or any schedule service.
my $base = 1760000000;
sub fixture {
	my ($id, $offset, $quality, $delay) = @_;
	my $dep = $base + $offset;
	my $arr = $dep + 1800;
	my %j = (
		id => $id, type => 'NX', line => 'RE6', no => 12345,
		from_name => 'Dortmund Hbf', to_name => 'Essen Hbf',
		sched_dep_ts => $dep, rt_dep_ts => $dep,
		sched_arr_ts => $arr, rt_arr_ts => $arr + $delay * 60,
		is_manual => 1, user_data => {time_quality => $quality},
	);
	for my $prefix (qw(sched rt)) {
		for my $pair ([dep => 'departure'], [arr => 'arrival']) {
			$j{"${prefix}_$pair->[1]"} = DateTime->from_epoch(
				epoch => $j{"${prefix}_$pair->[0]_ts"}, time_zone => 'Europe/Berlin');
		}
	}
	return \%j;
}
my @rides = (
	fixture(3, 0, 'actual', 4),
	fixture(2, -3600, 'estimated', 6),
	fixture(1, -86400, 'timetable', 0),
);
get '/list' => sub {
	my $c = shift;
	$c->render('_status_recent_journeys',
		journeys => $c->param('empty') ? [] : \@rides,
		date_format => $c->L('landingpage.date-format'));
};
my $t = Test::Mojo->new;
$t->get_ok('/list')->status_is(200)
	->text_is('#status-history-title', 'Letzte Fahrten')
	->text_is('.tlx-status-train', 'RE 6')
	->text_is('.tlx-status-origin strong', 'Dortmund Hbf')
	->text_is('.tlx-status-destination strong', 'Essen Hbf')
	->text_is('.tlx-status-destination .tlx-status-delay.is-late', '+4 min');
my $dom = $t->tx->res->dom;
is_deeply([map { $_->attr('href') } $dom->find('.tlx-status-ride')->each],
	[qw(/journey/3 /journey/2 /journey/1)], 'latest trips retain descending order');
is($dom->find('.tlx-status-date')->size, 2, 'date headers group consecutive trips');
is($dom->find('.tlx-status-delay')->size, 1, 'estimated and timetable-only trips do not show unsupported delays');
$t->get_ok('/list?lang=en-US')->status_is(200)
	->text_is('#status-history-title', 'Latest Trips')
	->text_like('.tlx-status-destination .tlx-status-sr-only', qr{Arrival});
$t->get_ok('/list?empty=1')->status_is(200)
	->text_is('.tlx-status-empty', 'Noch keine Fahrten erfasst.')
	->element_exists_not('.tlx-status-ride');
done_testing;
