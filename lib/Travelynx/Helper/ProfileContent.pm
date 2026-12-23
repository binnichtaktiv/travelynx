package Travelynx::Helper::ProfileContent;

# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use Exporter 'import';
use Mojo::DOM;
use Mojo::Util qw(xml_escape);
use Text::Markdown;

our @EXPORT_OK = qw(render_profile_content);

my %formatting_tag = map { $_ => 1 }
  qw(p em strong b i ul ol li blockquote code pre h1 h2 h3 h4 h5 h6);

sub _text {
	my ($value) = @_;
	return defined $value && !ref $value ? $value : q{};
}

# Absolute HTTP(S) only. No script/data schemes, control characters or
# backslashes. Escape the URL separately when writing an HTML attribute.
sub _web_url {
	my ($url) = @_;
	return defined $url
	  && $url =~ m{\Ahttps?://[^/\s?#\\\x00-\x1f\x7f][^\s\\\x00-\x1f\x7f]*\z}i;
}

# Generate only known HTML elements; do not copy arbitrary attributes or raw
# markup, including that produced by the Markdown renderer.
sub _safe_children {
	my ($node) = @_;
	my $html = q{};
	for my $child ( $node->child_nodes->each ) {
		if ( $child->type eq 'text' ) {
			$html .= xml_escape( $child->content );
		}
		elsif ( $child->type eq 'tag' ) {
			my $tag = $child->tag;
			if ( $formatting_tag{$tag} ) {
				$html .= "<$tag>" . _safe_children($child) . "</$tag>";
			}
			elsif ( $tag eq 'br' or $tag eq 'hr' ) {
				$html .= "<$tag>";
			}
			elsif ( $tag eq 'a' ) {
				my $href = $child->attr('href');
				my $label = _safe_children($child);
				$html .= _web_url($href)
				  ? '<a href="' . xml_escape($href) . '">' . $label . '</a>'
				  : $label;
			}
			elsif ( $tag eq 'img' ) {
				# Do not load remote images in personal profiles.
				$html .= xml_escape( $child->attr('alt') // q{} );
			}
		}
	}
	return $html;
}

sub _metadata_html {
	my ($value) = @_;
	my $html = q{};
	my $offset = 0;
	while ( $value =~ m{\[([^\]]+)\]\(([^)]+)\)}g ) {
		my ( $start, $end, $label, $url ) = ( $-[0], $+[0], $1, $2 );
		$html .= xml_escape( substr( $value, $offset, $start - $offset ) );
		$html .= _web_url($url)
		  ? '<a href="' . xml_escape($url) . '" rel="me">'
		  . xml_escape($label) . '</a>'
		  : xml_escape( substr( $value, $start, $end - $start ) );
		$offset = $end;
	}
	return $html . xml_escape( substr( $value, $offset ) );
}

# The persisted "html" fields are legacy derived data, not trusted input.
# Rebuild from source text for both HTML and JSON responses, including old
# profiles. Return only public content; never expose private template fields.
sub render_profile_content {
	my ($profile) = @_;
	$profile = {} unless ref $profile eq 'HASH';

	my $bio = ref $profile->{bio} eq 'HASH'
	  ? _text( $profile->{bio}{markdown} ) : q{};
	my $bio_html = q{};
	if ( length $bio ) {
		my $rendered = Text::Markdown->new->markdown( xml_escape($bio) );
		$bio_html = _safe_children( Mojo::DOM->new->xml(0)->parse($rendered) );
	}

	my @metadata;
	for my $entry ( @{ ref $profile->{metadata} eq 'ARRAY'
			? $profile->{metadata} : [] } ) {
		next unless ref $entry eq 'HASH' && ref $entry->{value} eq 'HASH';
		my $value = _text( $entry->{value}{markdown} );
		push @metadata, {
			key   => _text( $entry->{key} ),
			value => { markdown => $value, html => _metadata_html($value) },
		};
	}
	return {
		bio      => { markdown => $bio, html => $bio_html },
		metadata => \@metadata,
	};
}

1;
