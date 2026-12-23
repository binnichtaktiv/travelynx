# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
BEGIN {
	for my $dependency (qw(DateTime GIS::Distance JSON Crypt::Eksblowfish::Bcrypt)) {
		my $path = $dependency =~ s{::}{/}gr;
		plan skip_all => "Missing $dependency" unless eval {require "$path.pm";1};
	}
}
use Travelynx::Model::InTransit;
use Travelynx::Model::Users;
use JSON::PP ();

{
	package Local::DB;
	sub new {bless {calls=>[]},$_[0]}
	sub query {
		my ($self,$sql,@bind)=@_;
		push @{$self->{calls}},[$sql,@bind];
		return $self;
	}
	sub update {
		my ($self,@args)=@_;
		push @{$self->{calls}},['update',@args];
		return $self;
	}
	sub hashes {$_[0]}
	sub each {{user_id=>1,train_id=>'iris-trip',use_history=>0}}
	sub rows {1}
	package Local::Train;
	sub train_id {'iris-trip'}
	sub train_no {'123'}
}
my $db=Local::DB->new;
my $transit=Travelynx::Model::InTransit->new;
my @active=$transit->get_all_active(db=>$db);
is_deeply(\@active,[{user_id=>1,train_id=>'iris-trip',use_history=>0}],'lean worker entries returned');
is(scalar @{$db->{calls}},1,'one query including suggestion preference');
like($db->{calls}[0][0],qr/u\.use_history/,'history preference included');
unlike($db->{calls}[0][0],qr/\b(?:polyline|route|user_data|data)\b|select\s+\*/,'large payloads not selected');
like($db->{calls}[0][0],qr/where not i\.cancelled/,'cancelled checkins excluded');
like($db->{calls}[0][0],qr/order by i\.real_arrival, i\.user_id/,'ordered active arrivals');
$db->{calls}=[];
$transit->update_data(db=>$db,uid=>1,train_id=>'iris-trip',data=>{wagonorder_dep=>[1]});
is(scalar @{$db->{calls}},1,'data merged in a single statement');
like($db->{calls}[0][0],qr/set data = .*?\|\| \?::jsonb/s,'atomic top-level JSONB merge');
like($db->{calls}[0][0],qr/where user_id = \?\s+and train_id = \?/,'train and user scoped');
is_deeply(JSON::PP::decode_json($db->{calls}[0][1]),{wagonorder_dep=>[1]},'only new keys encoded');
is_deeply([@{$db->{calls}[0]}[2,3]],[1,'iris-trip'],'parameters bound');
$db->{calls}=[];
$transit->update_user_data(db=>$db,uid=>1,user_data=>{comment=>'test'});
like($db->{calls}[0][0],qr/set user_data = .*?\|\| \?::jsonb/s,'persistent user data merged separately');
is_deeply(JSON::PP::decode_json($db->{calls}[0][1]),{comment=>'test'},'comment patch preserved');
$db->{calls}=[];
$transit->update_departure_cancelled(db=>$db,uid=>1,dep_eva=>2,arr_eva=>3,train=>bless({},'Local::Train'));
is_deeply($db->{calls}[0][3],{user_id=>1,train_id=>'iris-trip',checkin_station_id=>2,checkout_station_id=>3},
	'IRIS cancellation update matches unique train ID, not recurring train number');
$db->{calls}=[];
Travelynx::Model::Users->new->use_history(db=>$db,uid=>1,set=>0);
is_deeply($db->{calls}[0],['update','users',{use_history=>0},{id=>1}],'zero history preference can be saved');
done_testing;
