#!/bin/sh
#
# Copyright (C) Markus Witt
# Copyright (C) Birte Kristina Friesel
#
# SPDX-License-Identifier: CC0-1.0

set -e

if ! [ -f travelynx.conf ] || ! [ -r travelynx.conf ]; then
	echo "Configuration file (travelynx.conf) is missing. Did you set up the '/local' mountpoint?"
	exit 1
fi

# /local is the canonical mount. Retain the old /app/local layout as
# a fallback for existing deployments of the standalone image.
if [ -f /local/email-transport.sh ] && [ -r /local/email-transport.sh ]; then
	. /local/email-transport.sh
elif [ -f local/email-transport.sh ] && [ -r local/email-transport.sh ]; then
	. local/email-transport.sh
else
	echo "Missing or unreadable email-transport.sh (expected a regular file)" >&2
	exit 1
fi

if [ "$1" = worker ] || [ "$1" = osmworker ]; then
	exec perl index.pl "$1"
fi

perl index.pl database migrate
exec hypnotoad -f index.pl
