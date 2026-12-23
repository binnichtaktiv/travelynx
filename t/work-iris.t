# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
BEGIN {
	for my $dependency (qw(Mojo::Base Mojo::Promise DateTime)) {
		my $path = $dependency =~ s{::}{/}gr;
		plan skip_all => "Missing $dependency" unless eval {require "$path.pm";1};
	}
}
use Travelynx::Command::work;

{
	package Local::Clock;
	sub epoch { 10_000 }
	sub clone { $_[0] }
	sub subtract { $_[0] }
	package Local::Wait;
	sub wait { 1 }
	package Local::App;
	sub in_transit {$_[0]}
	sub iris {$_[0]}
	sub log {$_[0]}
	sub debug {}
	sub error {push @{$_[0]{errors}},$_[1]}
	sub config {$_[0]{config}}
	sub delete_incomplete_checkins {0}
	sub get_all_active {
		return (
			{user_id=>1,train_id=>'missing-dep',is_iris=>1,dep_eva=>11,arr_eva=>12,
			 real_dep_ts=>9_900,real_arr_ts=>10_100,sched_dep_ts=>9_900,use_history=>0},
			{user_id=>2,train_id=>'missing-arr',is_iris=>1,dep_eva=>21,arr_eva=>22,
			 real_dep_ts=>1_000,real_arr_ts=>10_100,sched_dep_ts=>1_000,use_history=>0},
			{user_id=>3,train_id=>'manual',dep_eva=>31,arr_eva=>32,
			 real_dep_ts=>1_000,real_arr_ts=>2_000,use_history=>0},
		);
	}
	sub get_departures {
		my ($self,%opt)=@_;
		push @{$self->{stations}},$opt{station};
		return {results=>[]};
	}
	sub checkout_p {
		my ($self,%opt)=@_;
		push @{$self->{checkout}},$opt{uid};
		return bless {},'Local::Wait';
	}
	sub start {push @{$_[0]{commands}},$_[1]}
	package Local::Work;
	our @ISA=('Travelynx::Command::work');
	sub app {$_[0]{app}}
}
# Exercise the normal live worker in each synchronization configuration.
my $oauth = {id=>123,secret=>'test-only'};
for my $case (
	['default', {}, []],
	['disabled with credentials', {disable_traewelling=>1, traewelling=>{oauth=>$oauth}}, []],
	['opt-in without credentials', {disable_traewelling=>0}, []],
	['enabled', {disable_traewelling=>0, traewelling=>{oauth=>$oauth}}, ['traewelling']],
	['separate worker', {disable_traewelling=>0, traewelling=>{oauth=>$oauth,separate_worker=>1}}, []],
) {
	my ($label,$config,$expected)=@$case;
	subtest $label => sub {
		my $app=bless {stations=>[],checkout=>[],commands=>[],errors=>[],
			config=>{influxdb=>{}, %$config}},'Local::App';
		my $command=bless {app=>$app},'Local::Work';
		{
			no warnings qw(redefine once);
			local *DateTime::now=sub {bless {},'Local::Clock'};
			local *Mojo::Promise::timer=sub {bless {},'Local::Wait'};
			$command->run;
		}
		is_deeply($app->{stations},[11,12,22],'missing departure and arrival only skip their own update');
		is_deeply($app->{checkout},[3],'another manual journey still checked out');
		is_deeply($app->{commands},$expected,'synchronization only launched when enabled and not separate');
		is_deeply($app->{errors},[],'missing trains are not reported as errors');
	};
}
done_testing;
