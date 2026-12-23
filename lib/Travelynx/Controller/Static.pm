package Travelynx::Controller::Static;

# Copyright (C) 2020-2023 Birte Kristina Friesel
#
# SPDX-License-Identifier: AGPL-3.0-or-later
use Mojo::Base 'Mojolicious::Controller';

sub about {
	my ($self) = @_;

	$self->render( 'about', title => $self->L('ui.title.about') );
}

sub changelog {
	my ($self) = @_;

	$self->render( 'changelog', title => 'travelynx: Changelog' );
}

sub imprint {
	my ($self) = @_;

	return $self->render( 'not_found', status => 404 )
	  unless $self->legal_page_available('imprint');
	$self->render( 'imprint', title => $self->L('ui.title.imprint') );
}

sub legend {
	my ($self) = @_;

	$self->render( 'legend', title => $self->L('ui.title.legend') );
}

sub tos {
	my ($self) = @_;

	return $self->render( 'not_found', status => 404 )
	  unless $self->legal_page_available('terms-of-service');
	$self->render('terms-of-service');
}

1;
