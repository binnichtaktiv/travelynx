# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Test::More;
use lib 'lib';
use Travelynx::Model::OSMJobs;

{
	package Local::DB;
	sub new { bless {calls=>[], locked=>1, unlocked=>1, rows=>1}, $_[0] }
	sub db { $_[0] }
	sub dbh { $_[0] }
	sub disconnect { $_[0]{disconnected}++; 1 }
	sub query {
		my ($self,$sql,@bind) = @_;
		push @{$self->{calls}}, [$sql,@bind];
		die "acquire failure\n" if $self->{acquire_error} && $sql =~ /pg_try_advisory_lock/;
		die "release failure\n" if $self->{release_error} && $sql =~ /pg_advisory_unlock/;
		return bless {row=>{locked=>$self->{locked},unlocked=>$self->{unlocked}},rows=>$self->{rows}}, 'Local::Result';
	}
	package Local::Result;
	sub hash {$_[0]{row}}
	sub rows {$_[0]{rows}}
}

my $db = Local::DB->new;
my $jobs = Travelynx::Model::OSMJobs->new(pg=>$db);
my $called=0;
is($jobs->with_worker_lock(sub {
	is($_[0],$db,'processor uses lock connection');
	$called++;
}),1,'lock acquired');
is($called,1,'callback ran once');
like($db->{calls}[0][0],qr/pg_try_advisory_lock\(782211\)/,'same lock namespace');
like($db->{calls}[-1][0],qr/pg_advisory_unlock\(782211\)/,'explicitly released before pooling');
$db->{locked}=0;
is($jobs->with_worker_lock(sub {die 'must not run'}),0,'busy processor prevents second pass');
is($called,1,'no second worker processing');
like($db->{calls}[-1][0],qr/pg_try_advisory_lock/,'does not unlock another session');

$db->{locked}=1;
eval { $jobs->with_worker_lock(sub {die "processing failed\n"}) };
like($@,qr/processing failed/,'callback failure propagated');
like($db->{calls}[-1][0],qr/pg_advisory_unlock/,'lock released on exception');
ok(!$db->{disconnected},'healthy session retained');

$db->{release_error}=1;
eval { $jobs->with_worker_lock(sub {}) };
like($@,qr/release failure/,'release failure propagated');
is($db->{disconnected},1,'failed release discards session');
delete $db->{release_error};
$db->{acquire_error}=1;
eval { $jobs->with_worker_lock(sub {}) };
like($@,qr/acquire failure/,'acquisition failure propagated');
is($db->{disconnected},2,'ambiguous acquisition discards session');
delete $db->{acquire_error};
$db->{unlocked}=0;
eval { $jobs->with_worker_lock(sub {}) };
like($@,qr/lock lost/,'unexpected absent lock reported');
is($db->{disconnected},3,'lost session not pooled');

$jobs->recover_interrupted($db);
like($db->{calls}[-1][0],qr/where status = 'running'/,'recovery does not alter completed jobs');
like($db->{calls}[-1][0],qr/processed = 0, succeeded = 0, skipped = 0, failed = 0/,'retry resets stale counts');
my $counts={total=>2,processed=>1,succeeded=>1,skipped=>0,failed=>0};
$db->{rows}='0E0';
for my $call (
	sub {$jobs->update_progress(1,$counts,$db)},
	sub {$jobs->complete(1,$counts,$db)},
	sub {$jobs->fail(1,'error',$db)},
	sub {$jobs->complete_correction(1,{},$db)},
) {
	is($call->(),0,'deleted or nonrunning job returns false');
	like($db->{calls}[-1][0],qr/status = 'running'/,'updates restricted to running jobs');
}
done_testing;
