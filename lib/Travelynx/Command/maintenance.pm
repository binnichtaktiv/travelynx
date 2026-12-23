package Travelynx::Command::maintenance;

# Copyright (C) 2020-2023 Birte Kristina Friesel
#
# SPDX-License-Identifier: AGPL-3.0-or-later
use Mojo::Base 'Mojolicious::Command';

use DateTime;

has description => 'Prune unverified users, expired requests and requested account deletions';

has usage => sub { shift->extract_usage };

sub run {
	my ( $self, $filename ) = @_;

	my $now = DateTime->now( time_zone => 'Europe/Berlin' );
	my $verification_deadline = $now->clone->subtract( hours => 48 );
	my $deletion_deadline     = $now->clone->subtract( hours => 72 );

	my $db = $self->app->pg->db;
	my $tx = $db->begin;

	# Lock candidate accounts in ID order, re-evaluating the predicate
	# after concurrent verification or cancellation. All token operations
	# acquire the user row before modifying pending requests.
	my $candidates = $db->query(q{
		select id, email, status, extract(epoch from registered_at) as registered_ts,
			(status = 0 and registered_at < ?) as unverified,
			(deletion_requested < ?) as requested
		from users where (status = 0 and registered_at < ?)
			or deletion_requested < ? order by id for update
	}, $verification_deadline, $deletion_deadline, $verification_deadline, $deletion_deadline)->hashes->to_array;
	my @uids_to_delete = map { $_->{id} } grep { $_->{requested} && !$_->{unverified} } @$candidates;

	for my $user ( grep { $_->{unverified} } @$candidates ) {
		my $mail     = $user->{email};
		my $reg_date = DateTime->from_epoch(
			epoch     => $user->{registered_ts},
			time_zone => 'Europe/Berlin'
		);

		my $pending
		  = $db->select( 'mail_blacklist', ['num_tries'], { email => $mail } );
		my $pending_h = $pending->hash;

		if ($pending_h) {
			my $num_tries = $pending_h->{num_tries} + 1;
			$db->update(
				'mail_blacklist',
				{
					num_tries => $num_tries,
					last_try  => $reg_date
				},
				{ email => $mail }
			);
		}
		else {
			$db->insert(
				'mail_blacklist',
				{
					email     => $mail,
					num_tries => 1,
					last_try  => $reg_date
				}
			);
		}
		$self->app->users->delete(uid => $user->{id}, db => $db, in_transaction => 1);
		printf( "Pruned unverified user %d\n", $user->{id} );
	}

	my $res = $db->query(q{delete from pending_passwords where requested_at <= now() - interval '1 hour'});

	if ( my $rows = $res->rows ) {
		printf( "Pruned %d pending password reset(s)\n", $rows );
	}

	$res = $db->delete( 'pending_mails',
		{ requested_at => { '<', $verification_deadline } } );

	if ( my $rows = $res->rows ) {
		printf( "Pruned %d pending mail change(s)\n", $rows );
	}

	# Keep verified accounts indefinitely unless deletion was explicitly requested.

	if ( @uids_to_delete > 60 ) {
		printf STDERR (
			"About to delete %d accounts, which is quite a lot.\n",
			scalar @uids_to_delete
		);
		for my $uid (@uids_to_delete) {
			my $journeys_res = $db->select(
				'journeys',
				'count(*) as count',
				{ user_id => $uid }
			)->hash;
			printf STDERR (
				" - UID %5d (%4d journeys)\n",
				$uid, $journeys_res->{count}
			);
		}
		say STDERR 'Aborting maintenance. Please investigate.';
		exit(1);
	}

	for my $uid (@uids_to_delete) {
		say "Deleting uid ${uid}...";
		my $count = $self->app->users->delete(
			uid            => $uid,
			db             => $db,
			in_transaction => 1
		);
		printf( "    %d tokens, %d monthly stats, %d journeys\n",
			$count->{tokens}, $count->{stats}, $count->{journeys} );
	}

	$tx->commit;
}

1;

__END__

=head1 SYNOPSIS

  Usage: index.pl maintenance

  Prunes unverified users, expired requests and accounts with a confirmed deletion request.
