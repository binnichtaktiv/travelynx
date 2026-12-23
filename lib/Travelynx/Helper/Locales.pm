package Travelynx::Helper::Locales;

use strict;
use warnings;
use utf8;

#BEGIN { package Locale::Maketext; sub DEBUG() {1} };
#BEGIN { package Locale::Maketext::Guts; sub DEBUG() {1} };

use base qw(Locale::Maketext);

use Locale::Maketext::Lexicon {
	_decode => 1,
	'*'     => [ Gettext => 'share/locales/*.po' ],
};

# Normalize old account preferences and regional browser variants.
sub normalize_language {
	my ($language) = @_;
	return undef unless defined $language;
	return 'de-DE' if $language =~ /\A de (?: [-_] [a-z0-9]+ )* \z/ix;
	return 'en-US' if $language =~ /\A en (?: [-_] [a-z0-9]+ )* \z/ix;
	return undef;
}

sub browser_languages {
	my ($header) = @_;
	my @preferences;
	for my $entry ( split /,/, $header // '' ) {
		my ( $language, @params ) = split /\s*;\s*/, $entry;
		$language =~ s/^\s+|\s+$//g;
		my $quality = 1;
		for my $param (@params) {
			$quality = $1 if $param =~ /\A q=(0(?:\.\d{0,3})?|1(?:\.0{0,3})?) \z/ix;
		}
		push @preferences, [ $language, $quality, scalar @preferences ] if $quality > 0;
	}
	return map { $_->[0] }
		sort { $b->[1] <=> $a->[1] || $a->[2] <=> $b->[2] } @preferences;
}

sub select_language {
	for my $language (@_) {
		my $normalized = normalize_language($language);
		return $normalized if defined $normalized;
	}
	return 'en-US';
}

sub select_handle {
	my $language = select_language(@_);
	my $handle = __PACKAGE__->get_handle($language);
	# Both catalogs are complete; never recursively fall back to the same handle.
	$handle->fail_with('failure_handler_auto');
	return $handle;
}


# Legacy worker and validation messages are persisted or returned by internal APIs.
# Translate recognized messages only; never treat arbitrary input as a format string.
my %message_keys = (
	"Zeitstempel der Unterwegshalte müssen monoton steigend sein (keine Zeitreisen und keine Portale)" => "ui.message.stop-times-order",
	"Routenberechnung fehlgeschlagen" => "ui.message.route-calculation-failed",
	"Keine passende Bahnverbindung gefunden" => "ui.message.no-suitable-rail-connection-found",
	"Zeitlimit erreicht" => "ui.message.time-limit-reached",
	"Vorhandene Strecke passt nicht zur Fahrt" => "ui.message.existing-track-does-not-match-the-journey",
	"Kein Schienenverkehr" => "ui.message.not-a-rail-journey",
	"Fahrt enthält weniger als zwei Halte" => "ui.message.journey-contains-fewer-than-two-stops",
	"Start/Ziel nicht in Route gefunden" => "ui.message.origin-destination-not-found-on-the-route",
	"Mindestens ein Halt hat keine Koordinaten" => "ui.message.at-least-one-stop-has-no-coordinates",
	"Mindestens ein Halt liegt nicht nahe genug an einem verwendbaren OSM-Bahnknoten" => "ui.message.at-least-one-stop-is-too-far-from-a-usable-osm-rail-node",
	"Fahrt wurde gelöscht" => "ui.message.journey-was-deleted",
	"Fahrt wurde zwischenzeitlich geändert" => "ui.message.journey-has-changed-in-the-meantime",
	"Ungültige Router-Koordinaten" => "ui.message.invalid-router-coordinates",
	"Ungültige Haltezuordnung" => "ui.message.invalid-stop-assignment",
	"Die zusammenhängende Route konnte nicht rekonstruiert werden" => "ui.message.the-continuous-route-could-not-be-reconstructed",
	"OSM-Router Prozessfehler" => "ui.message.osm-router-process-error",
	"Weitere Informationen stehen im Serverprotokoll." => "ui.message.see-the-server-log-for-more-information",
	"Bitte einen gültigen Streckenabschnitt auswählen." => "ui.message.please-select-a-valid-route-section",
	"Eine Routenberechnung läuft bereits. Bitte warte auf deren Abschluss." => "ui.message.a-route-calculation-is-already-running-please-wait-for-it-to",
	"Diese Vorschau ist nicht mehr verfügbar." => "ui.message.this-preview-is-no-longer-available",
	"Die Fahrt wurde geändert oder es liegt keine gültige Vorschau vor." => "ui.message.the-journey-has-changed-or-no-valid-preview-is-available",
	"Die neue Route ist ungültig. Die bisherige Route bleibt erhalten." => "ui.message.the-new-route-is-invalid-the-existing-route-is-retained",
	"Die korrigierte Route wurde übernommen." => "ui.message.the-corrected-route-has-been-applied",
	"Ungültige Aktion" => "ui.message.invalid-action",
	"Eine Routenberechnung läuft bereits." => "ui.message.a-route-calculation-is-already-running",
	"Die Routenberechnung wurde gestartet." => "ui.message.route-calculation-has-started",
	"Fahrplandienst derzeit nicht verfügbar." => "ui.message.schedule-service-is-currently-unavailable",
	"Zeitlimit beim Fahrplandienst erreicht." => "ui.message.schedule-service-timed-out",
	"Bahnhof nicht gefunden." => "ui.message.station-not-found",
	"Ungültiges Datum" => "ui.message.invalid-date",
	"Ungültiger Zeitraum" => "ui.message.invalid-date-range",
	"Der aktuelle Jahresrückblick wird erst zum Jahresende (am 31.12.) freigeschaltet" => "ui.message.the-current-year-in-review-becomes-available-on-december-31",
	"Keine Fahrten im angefragten Jahr gefunden." => "ui.message.no-journeys-found-in-the-requested-year",
	"Keine Fahrten im angefragten Monat gefunden." => "ui.message.no-journeys-found-in-the-requested-month",
	"Ungültige Zeitqualität." => "ui.message.invalid-time-quality",
	"Bitte wähle eine GPX-Datei und die Art der Strecke." => "ui.message.please-select-a-gpx-file-and-the-track-type",
	"GPX-Datei ist größer als 10 MiB." => "ui.message.gpx-file-exceeds-10-mib",
	"Die Fahrt oder ihre Route wurde zwischenzeitlich geändert. Bitte versuche es erneut." => "ui.message.the-journey-or-its-route-has-changed-please-try-again",
	"Für eine Vorlage müssen Zug, Start und Ziel ausgefüllt sein." => "ui.message.a-template-requires-a-train-origin-and-destination",
	"Datum oder Uhrzeit ist ungültig." => "ui.message.invalid-date-or-time",
	"Bitte Datum, Abfahrtszeit und Ankunftszeit ausfüllen oder die erweiterten Zeitfelder verwenden." => "ui.message.please-enter-the-date-departure-time-and-arrival-time-or-use",
	"Die gespeicherte Route der vorherigen Fahrt wurde übernommen." => "ui.message.the-saved-route-from-the-previous-journey-has-been-copied",
	"Die vorherige Route passt nicht mehr oder ist nicht verfügbar. Die Fahrt wurde ohne Route gespeichert." => "ui.message.the-previous-route-no-longer-matches-or-is-unavailable-the-j",
	"Fahrt nicht gefunden." => "ui.message.journey-not-found",
	"Die Fahrt hat keine zuordenbare Halteliste." => "ui.message.the-journey-has-no-matchable-stop-list",
	"Gefahrener Streckenabschnitt nicht eindeutig gefunden." => "ui.message.the-ridden-section-could-not-be-uniquely-identified",
	"Bitte einen Vorlagennamen mit maximal 48 Zeichen eingeben." => "ui.message.please-enter-a-template-name-of-up-to-48-characters",
	"Fahrt muss als „Typ Nummer“ oder „Typ Linie Nummer“ eingegeben werden." => "ui.message.enter-the-journey-as-type-number-or-type-line-number",
	"Ankunftszeit muss nach Abfahrtszeit liegen" => "ui.message.arrival-time-must-be-after-departure-time",
	"Sicherheitscheck fehlgeschlagen. Bitte die Seite neu laden." => "ui.message.security-check-failed-please-reload-the-page",
	"Gefahrener Streckenabschnitt nicht im Track gefunden" => "ui.message.ridden-section-not-found-in-the-track",
	"Unbekannter Startbahnhof" => "ui.message.unknown-origin-station",
	"Unbekannter Zielbahnhof" => "ui.message.unknown-destination-station",
	"Start und Ziel müssen in Fahrtrichtung im Fahrweg vorkommen." => "ui.message.origin-and-destination-must-appear-in-travel-order-on-the-ro",
	"Fahrtdistanz konnte nicht aktualisiert werden" => "ui.message.journey-distance-could-not-be-updated",
	"Die geplante Dauer dieser Fahrt ist ≤ 0." => "ui.message.the-scheduled-duration-of-this-journey-is-0",
	"Die Dauer dieser Fahrt ist ≤ 0." => "ui.message.the-duration-of-this-journey-is-0",
	"Die Fahrt ist länger als drei Tage." => "ui.message.the-journey-takes-more-than-three-days",
	"Die berechnete Geschwindigkeit beträgt über 2000 km/h." => "ui.message.the-calculated-speed-exceeds-2-000-km-h",
	"Ungültige GPX-Datei (UTF-8 erforderlich)." => "ui.message.invalid-gpx-file-utf-8-required",
	"Ungültige GPX-Datei (XML-Deklaration)." => "ui.message.invalid-gpx-file-xml-declaration",
	"GPX-Dateien mit DTD werden nicht unterstützt." => "ui.message.gpx-files-with-dtds-are-not-supported",
	"Ungültige GPX-Datei (XML)." => "ui.message.invalid-gpx-file-xml",
	"Nur GPX 1.0 und 1.1 mit Trackpunkten werden unterstützt." => "ui.message.only-gpx-1-0-and-1-1-with-track-points-are-supported",
	"Die Datei enthält mehrere Tracks oder Tracksegmente. Bitte lade nur einen durchgehenden Track für diese Fahrt hoch." => "ui.message.the-file-contains-multiple-tracks-or-track-segments-upload-o",
	"Die GPX-Datei enthält keine Trackpunkte." => "ui.message.the-gpx-file-contains-no-track-points",
	"Ungültige GPX-Koordinaten oder mehr als 200.000 Trackpunkte." => "ui.message.invalid-gpx-coordinates-or-more-than-200-000-track-points",
	"Die GPX-Datei benötigt mindestens zwei Trackpunkte." => "ui.message.the-gpx-file-requires-at-least-two-track-points",
	"Die Fahrt benötigt mindestens zwei bekannte Halte." => "ui.message.the-journey-requires-at-least-two-known-stops",
	"Ungültige GPX-Koordinaten." => "ui.message.invalid-gpx-coordinates",
	"Die GPX-Datei enthält keine Strecke." => "ui.message.the-gpx-file-contains-no-track",
	"Track oder Halteliste zu groß. Bitte vereinfache die GPX-Datei." => "ui.message.track-or-stop-list-too-large-please-simplify-the-gpx-file",
	"Zu viele mögliche Haltezuordnungen. Bitte vereinfache die GPX-Datei." => "ui.message.too-many-possible-stop-assignments-please-simplify-the-gpx-f",
	"Lokale OSM-Bahnnetzdaten sind nicht konfiguriert oder nicht lesbar." => "ui.message.local-osm-rail-data-is-not-configured-or-readable",
	"Der OSM-Rekonstruktionsauftrag konnte nicht angelegt werden. Details stehen im Serverprotokoll." => "ui.message.the-osm-reconstruction-job-could-not-be-created-see-the-server",
	"Lokale OSM-Bahnnetzdaten sind nicht lesbar." => "ui.message.local-osm-rail-data-is-not-readable",
	"Bitte mindestens eine Zwischenstation angeben." => "ui.message.please-enter-at-least-one-via-station",
	"Ein Stationsname ist zu lang." => "ui.message.a-station-name-is-too-long",
	"Die Routenvorschau wird berechnet." => "ui.message.the-route-preview-is-being-calculated",
	"Vorschau verworfen. Die bisherige Route bleibt erhalten." => "ui.message.preview-discarded-the-existing-route-is-retained",
	"Fahrt wurde geändert oder gelöscht" => "ui.message.journey-was-changed-or-deleted",
	"OSM-Router Zeitlimit erreicht" => "ui.message.osm-router-timed-out",
	"Mindestens ein Halt hat keine Stations-ID oder Koordinaten." => "ui.message.at-least-one-stop-has-no-station-id-or-coordinates",
	"Die geplante Dauer dieser Fahrt ist ≤ 0. Teleportation und Zeitreisen werden in diesem Universum nicht unterstützt." => "ui.message.the-scheduled-duration-of-this-journey-is-0-teleportation-and",
	"Die Dauer dieser Fahrt ist ≤ 0. Teleportation und Zeitreisen werden in diesem Universum nicht unterstützt." => "ui.message.the-duration-of-this-journey-is-0-teleportation-and-time-trave",
	"Die berechnete Geschwindigkeit beträgt über 2000 km/h. Das wirkt unrealistisch." => "ui.message.the-calculated-speed-exceeds-2-000-km-h-that-seems-unrealistic",
	"Keine Fahrten an diesem Tag." => "ui.message.no-journeys-on-this-day",
	"Eine Station ohne Geokoordinaten wurde nicht berücksichtigt." => "ui.message.one-station-without-coordinates-was-omitted",
	"Invalid journey ID" => "ui.message.invalid-journey-id",
);

sub localize_message {
	my ($handle, $message) = @_;
	return $message unless defined $message;
	return $handle->maketext($message_keys{$message}) if exists $message_keys{$message};
	if ( $message =~ m{\AUnbekannte Zwischenstation: (.*)\z}s ) {
		return sprintf( $handle->maketext('ui.message.unknown-via'), $1 );
	}
	if ( $message =~ m{\ADie Fahrt hat (\d+) Unterwegshalte\.  Stimmt das wirklich\?\z} ) {
		return sprintf( $handle->maketext('ui.message.many-stops'), $1 );
	}
	if ( $message =~ m{\AUnbekannte Unterwegshalte: (.*)\z}s ) {
		return sprintf( $handle->maketext('ui.message.unknown-stops'), $1 );
	}
	if ( $message =~ m{\AUnbekannter Unterwegshalt: (.*)\z}s ) {
		return sprintf( $handle->maketext('ui.message.unknown-stop'), $1 );
	}
	if ( $message =~ m{\AUnbekannte Station\(en\): (.*)\z}s ) {
		return sprintf( $handle->maketext('ui.message.unknown-stations'), $1 );
	}
	if ( $message =~ m{\AUngültige Zeitangabe: (.*)\z}s ) {
		return sprintf( $handle->maketext('ui.message.invalid-time'), $1 );
	}
	if ( $message =~ m{\A(.*): Ungültiges Datums-/Zeitformat\z}s ) {
		return sprintf( $handle->maketext('ui.message.invalid-datetime'), $1 );
	}
	if ( $message =~ m{\AUngültiger Zeitstempel am Halt (.*)\z}s ) {
		return sprintf( $handle->maketext('ui.message.invalid-stop-time'), $1 );
	}
	if ( $message =~ m{\ADer Track passt nicht zur Halteliste: (.*) konnte in Fahrtrichtung nicht innerhalb von 1,5 km zugeordnet werden\.\z}s ) {
		return sprintf( $handle->maketext('ui.message.track-stop-mismatch'), $1 );
	}
	if ( $message =~ m{\ABerechnung nach (\d+) Minuten abgebrochen\.\z}s ) {
		return sprintf( $handle->maketext('ui.message.timeout-minutes'), $1 );
	}
	if ( $message =~ m{\ABerechnung nach (\d+) Sekunden abgebrochen\.\z}s ) {
		return sprintf( $handle->maketext('ui.message.timeout-seconds'), $1 );
	}
	if ( $message =~ m{\A(\d+) Stationen ohne Geookordinaten wurden nicht berücksichtigt\.\z}s ) {
		return sprintf( $handle->maketext('ui.message.skipped-stations'), $1 );
	}
	if ( $message =~ m{\AOSM-Router Zeitlimit erreicht: (\d+)s\z}s ) {
		return sprintf( $handle->maketext('ui.message.router-timeout'), $1 );
	}
	return $message;
}

sub init {
	my ($self) = @_;
	return $self->SUPER::init( @_[ 1 .. $#_ ] );
}

1;
