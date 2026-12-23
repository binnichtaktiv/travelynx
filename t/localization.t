# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;
use Test::More;
use JSON::PP qw(decode_json);
use Encode qw(encode_utf8);

BEGIN {
	plan skip_all => 'Locale::Maketext::Lexicon unavailable'
	  unless eval { require Locale::Maketext::Lexicon; 1 };
}
use Travelynx::Helper::Locales;

is(Travelynx::Helper::Locales::select_language('en-GB'), 'en-US', 'legacy English preference');
is(Travelynx::Helper::Locales::select_language('de-AT'), 'de-DE', 'regional German preference');
is(Travelynx::Helper::Locales::select_language('fr-FR'), 'en-US', 'unsupported language fallback');
is(Travelynx::Helper::Locales::select_language(
	Travelynx::Helper::Locales::browser_languages('en-GB;q=0.4,de-DE;q=0.9')),
	'de-DE', 'browser preference quality honored');
is(Travelynx::Helper::Locales::select_language(
	Travelynx::Helper::Locales::browser_languages('de-DE;q=0,en;q=0.5')),
	'en-US', 'quality zero excluded');

for my $locale (qw(de-DE en-US)) {
	my $handle = Travelynx::Helper::Locales::select_handle($locale);
	is($handle->maketext('ui.locale.tag'), $locale, 'actual supported language handle');
	(my $file = $locale) =~ s/-/_/g;
	open my $fh, '<:encoding(UTF-8)', "share/locales/$file.po" or die $!;
	my $key;
	while (my $line = <$fh>) {
		if ($line =~ /^msgid (".*")$/) {
			$key = decode_json(encode_utf8($1));
		}
		elsif ($line =~ /^msgstr (".*")$/ && $key) {
			my $expected = decode_json(encode_utf8($1));
			is($handle->maketext($key), $expected, "$locale: $key");
		}
	}
	close $fh;
}
my $en = Travelynx::Helper::Locales::select_handle('en-US');
is(Travelynx::Helper::Locales::localize_message($en, 'Zeitlimit erreicht'), 'Time limit reached', 'persisted routing diagnostic localized');
is(Travelynx::Helper::Locales::localize_message($en, 'Unbekannte Zwischenstation: Example'), 'Unknown via station: Example', 'dynamic error localized');
is(Travelynx::Helper::Locales::localize_message($en, 'unknown [system,unsafe]'), 'unknown [system,unsafe]', 'unknown diagnostic is opaque data');
done_testing;
