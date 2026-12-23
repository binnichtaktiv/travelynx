#!/usr/bin/env perl
# SPDX-License-Identifier: MIT
use strict;
use warnings;
use Test::More;
use lib 'lib';
use Travelynx::Helper::WagonFormation qw(formation_display);

{
	package TestCarriage;
	sub new { my ($class, %data) = @_; bless \%data, $class }
	sub is_locomotive { $_[0]{locomotive} }
	sub is_powercar { $_[0]{powercar} }
	sub is_closed { $_[0]{closed} }
	sub has_first_class { $_[0]{first} }
	sub has_second_class { $_[0]{second} }
	sub number { $_[0]{number} }
	sub type { $_[0]{type} }

	package TestGroup;
	sub new { my ($class, @cars) = @_; bless \@cars, $class }
	sub carriages { @{$_[0]} }

	package TestFormation;
	sub new { my ($class, $direction, @groups) = @_; bless {direction => $direction, groups => \@groups}, $class }
	sub groups { @{$_[0]{groups}} }
	sub direction { $_[0]{direction} }
}

my $a = TestCarriage->new(number => 21, first => 1, second => 1);
my $b = TestCarriage->new(number => 22, second => 1);
my $c = TestCarriage->new(number => 23, closed => 1, first => 1);
my $d = TestCarriage->new(type => 'Bordrestaurant');
my $e = TestCarriage->new(first => 1);
my $loco = TestCarriage->new(locomotive => 1);
my $power = TestCarriage->new(powercar => 1);
my $formation = TestFormation->new(100,
	TestGroup->new($loco),
	TestGroup->new($a, $b, $power),
	TestGroup->new($c, $d, $e));
my $right = formation_display($formation, undef);
is($right->{direction}, 'r', 'schematic direction retained');
ok(!$right->{known_platform}, 'platform orientation not asserted when unknown');
is(scalar @{$right->{groups}}, 2, 'empty locomotive-only group omitted');
is_deeply([map {$_->{kind}} map {@$_} @{$right->{groups}}],
	[qw(mixed second closed other first)], 'all classes, closed status and special types represented');
is($right->{groups}[0][0]{number}, 21, 'number retained alongside mixed classes');
is($right->{groups}[1][0]{number}, 23, 'number retained for closed carriage');
is($right->{groups}[1][1]{type}, 'Bordrestaurant', 'special carriage type retained');
my $aligned = formation_display($formation, 'r');
ok($aligned->{known_platform}, 'platform orientation available');
is_deeply($aligned->{groups}, $right->{groups}, 'matching platform direction leaves order intact');
my $left = formation_display($formation, 'l');
is($left->{direction}, 'l', 'left-facing platform orientation');
is_deeply($left->{groups}, [map {[reverse @$_]} reverse @{$right->{groups}}],
	'opposite direction reverses both groups and carriages');
my $other = TestFormation->new(0, TestGroup->new($a, $b));
is(formation_display($other, undef)->{direction}, 'l', 'left schematic direction retained');
is(formation_display($other, 'r')->{groups}[0][0]{number}, 22, 'left-to-right platform reorientation works');
is_deeply(formation_display(TestFormation->new(100, TestGroup->new($loco, $power)), undef)->{groups},
	[], 'no display for train with no passenger carriages');
done_testing;
