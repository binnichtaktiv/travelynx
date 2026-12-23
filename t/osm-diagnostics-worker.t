# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
BEGIN {
	for my $dependency (qw(Mojo::Base Mojo::JSON)) {
		my $path = $dependency =~ s{::}{/}gr;
		plan skip_all => "Missing $dependency" unless eval {require "$path.pm";1};
	}
}
use Travelynx::Command::osmroutes;

{
	package Local::App;
	sub osm_jobs {$_[0]}
	sub journeys {$_[0]}
	sub home {$_[0]}
	sub log {$_[0]}
	sub child {$_[0]}
	sub to_string {'scripts/osm-rail-router.py'}
	sub info {}
	sub debug {}
	sub error {}
	sub journey_candidates {
		[
			{id=>1,has_track=>1,train_type=>'RE'},
			{id=>2,has_track=>0,train_type=>'RE'},
			{id=>3,has_track=>0,train_type=>'ICE'},
			{id=>4,has_track=>0,train_type=>'RE'},
			{id=>5,has_track=>0,train_type=>'BUS'},
			{id=>6,has_track=>0,train_type=>'RE'},
		]
	}
	sub get {
		my ($self,%opt)=@_;
		push @{$self->{fetched}},$opt{journey_id};
		die "private database exception" if $opt{journey_id} == 6;
		return {id=>$opt{journey_id},route=>[['A'],['B'],['C']],polyline=>[]};
	}
	sub update_progress {
		my ($self,$id,$counts,$db,$failure)=@_;
		push @{$self->{progress}},{%$counts,detail=>$failure};
		return 1;
	}
	sub complete {$_[0]{done}={%{$_[2]}};1}
	package Local::Command;
	our @ISA=('Travelynx::Command::osmroutes');
	sub app {$_[0]{app}}
	sub _start_reconstruction {
		my ($self,$journey)=@_;
		return (0,'Mindestens ein Halt hat keine Koordinaten') if $journey->{id} == 4;
		return (1,undef);
	}
	sub _finish_reconstruction {
		my ($self,$journey)=@_;
		return (0,'Keine plausible Bahnverbindung zwischen Halt 2 und Halt 3 gefunden') if $journey->{id} == 2;
		return (1,undef);
	}
}

local $ENV{TRAVELYNX_OSM_RAIL_DB} = "scripts/osm-rail-router.py";
local $ENV{TRAVELYNX_OSM_PARALLEL} = 2;
my $app=bless {fetched=>[],progress=>[]},'Local::App';
my $command=bless {app=>$app},'Local::Command';
$command->_process_job({id=>1,user_id=>2,nightly_date=>'2026-03-29'}, bless({},'Local::DB'));
is_deeply($app->{fetched},[2,3,4,6],'only missing routable journeys fetched by nightly worker');
is_deeply($app->{done},{total=>5,processed=>5,succeeded=>1,skipped=>1,failed=>3},
	'per-journey failures preserve exact counts');
is_deeply([map {$_->{processed}} @{$app->{progress}}],[1,2,3,4,5],'one update after each processed ride');
my @failures = grep {defined $_} map {$_->{detail}} @{$app->{progress}};
is_deeply([map {$_->{journey_id}} @failures],[2,4,6],'precise failure IDs');
is_deeply($failures[0]{segment},['B','C'],'actual segment from failed router');
is($failures[1]{reason},'Mindestens ein Halt hat keine Koordinaten','validation failure persisted');
is($failures[2]{reason},'Routenberechnung fehlgeschlagen','internal exception translated');
unlike($failures[2]{detail},qr/private database exception/,'private error stays in log');
done_testing;
