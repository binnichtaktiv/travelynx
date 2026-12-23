package Travelynx::Helper::Sendmail;

# Copyright (C) 2020-2023 Birte Kristina Friesel
#
# SPDX-License-Identifier: AGPL-3.0-or-later

use strict;
use warnings;
use feature 'try';

use 5.040;

use DateTime;
use Encode                qw(encode);
use Email::Sender::Simple qw(sendmail);
use MIME::Entity;

sub new {
	my ( $class, %opt ) = @_;

	return bless( \%opt, $class );
}

sub custom {
	my ( $self, $to, $subject, $body ) = @_;

	my $reg_mail = MIME::Entity->build(
		To             => $to,
		From           => $self->{config}{from},
		Subject        => encode( 'MIME-Header', $subject ),
		Type           => 'text/plain;format=flowed',
		Charset        => 'UTF-8',
		Encoding       => 'quoted-printable',
		Data           => encode( 'utf-8', $body ),
		"MIME-Version" => '1.0',
		"Date"         => DateTime->now->strftime("%a, %d %b %Y %H:%M:%S %z"),
	);

	if ( $self->{config}->{disabled} ) {

		# Do not send mail in dev mode
		$self->{log}->info("sendmail to ${to}: ${subject}\n\n${body}");
		return 1;
	}

	try {
		return sendmail($reg_mail);
	}
	catch ($e) {
		$self->{log}->error("Sendmail.pm: sendmail error ${e}");
		return 0;
	}
}

1;
