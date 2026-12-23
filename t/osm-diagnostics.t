# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;
use Test::More;
use JSON::PP ();
use lib 'lib';
use Travelynx::Helper::OSMFailure qw(journey_failure);
use Travelynx::Helper::OSMConfig qw(nightly_enabled);
use Travelynx::Helper::TrainLabel qw(train_label);
use Travelynx::Model::OSMJobs;

my $route = [['Dortmund Hbf'], ['Bochum Hbf'], ['Essen Hbf'], ['Dortmund Hbf']];
is_deeply(journey_failure(42,
	'Keine plausible Bahnverbindung zwischen Halt 2 und Halt 3 gefunden (auch mit bis zu 24 Gleiskandidaten je Halt)', $route),
	{journey_id=>42,reason=>'Keine passende Bahnverbindung gefunden',
	 segment=>['Bochum Hbf','Essen Hbf']}, 'retry message maps actual router positions');
is_deeply(journey_failure(42, 'Keine plausible Bahnverbindung zwischen Halt 3 und Halt 4 gefunden', $route)->{segment},
	['Essen Hbf','Dortmund Hbf'], 'repeated stop occurrence retained');
for my $reason ('Keine plausible Bahnverbindung zwischen Halt 0 und Halt 1 gefunden',
	'Keine plausible Bahnverbindung zwischen Halt 2 und Halt 5 gefunden',
	'Keine plausible Bahnverbindung über alle Halte gefunden') {
	ok(!exists journey_failure(42,$reason,$route)->{segment}, 'no invented section for invalid or unknown leg');
}
is_deeply(journey_failure(42,'OSM-Router Zeitlimit erreicht: 600s',$route),
	{journey_id=>42,reason=>'Zeitlimit erreicht',detail=>'Berechnung nach 10 Minuten abgebrochen.'},
	'timeout preserves configured duration, not a fictional section');
is(journey_failure(42,'OSM-Router Zeitlimit erreicht: 61s')->{detail},
	'Berechnung nach 61 Sekunden abgebrochen.', 'non-minute timeout');
is(journey_failure(42,'Mindestens ein Halt hat keine Koordinaten')->{reason},
	'Mindestens ein Halt hat keine Koordinaten','validation reason');
unlike(JSON::PP->new->encode(journey_failure(42,'secret database exception /private/path')),
	qr/secret|private.path/,'unexpected error kept out of UI');
is(train_label({type=>'NX',line=>'RE3',no=>'12345'}),'RE 3','public designation');
is(train_label({type=>'ICE',line=>'10',no=>'123'}),'ICE 123','long distance number');

{
	local $ENV{TRAVELYNX_OSM_NIGHTLY};
	delete $ENV{TRAVELYNX_OSM_NIGHTLY};
	ok(nightly_enabled(),'nightly default on');
	$ENV{TRAVELYNX_OSM_NIGHTLY}=0;
	ok(!nightly_enabled(),'nightly can be disabled');
}

{
	package Local::DB;
	sub db {$_[0]}
	sub query {
		my ($self,$sql,@args)=@_;
		push @{$self->{calls}},[$sql,@args];
		return bless {row=>$self->{row}, list=>$self->{list}},'Local::Result';
	}
	package Local::Result;
	sub expand {$_[0]}
	sub hash {$_[0]{row}}
	sub hashes {$_[0]}
	sub to_array {$_[0]{list}}
	sub rows {1}
}
my $db=bless {calls=>[]},'Local::DB';
my $jobs=Travelynx::Model::OSMJobs->new(pg=>$db);
is($jobs->enqueue_nightly($db,1774746300),1,'schedule returns inserted count');
my $query=$db->{calls}[-1];
like($query->[0],qr/at time zone 'Europe\/Berlin'/,'Berlin local date');
like($query->[0],qr/time '03:00'.*time '06:00'/s,'night window');
like($query->[0],qr/not j\.cancelled/,'cancelled excluded');
like($query->[0],qr/p\.polyline is null or p\.polyline = '\[\]'::jsonb/,'only absent or empty tracks');
like($query->[0],qr/previous\.nightly_date = c\.ts::date/,'persistent once per date');
like($query->[0],qr/on conflict do nothing/,'both uniqueness constraints respected');
is($query->[1],1774746300,'test clock parameter bound');

my $counts={total=>2,processed=>1,succeeded=>0,skipped=>0,failed=>1};
my $failure=journey_failure(42,'OSM-Router Zeitlimit erreicht: 600s');
$jobs->update_progress(4,$counts,$db,$failure);
$query=$db->{calls}[-1];
like($query->[0],qr/failure_details \|\| \?::jsonb/,'atomic append along with progress');
is($query->[6],100,'bounded error list');
is_deeply(JSON::PP->new->decode($query->[7]),[$failure],'failure payload bound');
$jobs->update_progress(4,$counts,$db);
is($db->{calls}[-1][7],'[]','successful step appends nothing');
$jobs->recover_interrupted($db);
like($db->{calls}[-1][0],qr/failure_details = '\[\]'::jsonb/,'retry clears old failure details');

$db->{row}={id=>4,status=>'done',failure_details=>[$failure,journey_failure(99,undef)]};
$db->{list}=[{journey_id=>42,type=>'NX',line=>'RE3',no=>'12345',dep_name=>'Dortmund Hbf',
	arr_name=>'Essen Hbf',departure_date=>'10.02.2024'}];
my $latest=$jobs->latest(7);
is_deeply($latest->{failure_details}[0]{journey},
	{train=>'RE 3',from=>'Dortmund Hbf',to=>'Essen Hbf',date=>'10.02.2024'},
	'public line, date and route loaded');
ok(!exists $latest->{failure_details}[1]{journey},'deleted/other-user journey not linked');
is_deeply([@{$db->{calls}[-1]}[1..3]],[7,42,99],'journey lookup scoped to owner and error ids');
unlike($db->{calls}[-1][0],qr/\b(?:polyline|route|user_data)\b/,'no large track payload');
done_testing;
