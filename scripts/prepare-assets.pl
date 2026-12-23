#!/usr/bin/env perl
# SPDX-License-Identifier: MIT
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Travelynx::Helper::Assets qw(prepare_assets);

print 'Asset hash: ', prepare_assets("$FindBin::Bin/../public"), "\n";
