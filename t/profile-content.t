# SPDX-License-Identifier: MIT
use strict;
use warnings;
use Test::More;
use lib 'lib';

BEGIN {
	for my $dependency (qw(Mojo::DOM Mojo::Util Text::Markdown)) {
		my $path = $dependency =~ s{::}{/}gr;
		plan skip_all => "Missing $dependency" unless eval { require "$path.pm"; 1 };
	}
}

use Mojo::DOM;
use Travelynx::Helper::ProfileContent qw(render_profile_content);

sub profile_dom {
	my ($bio) = @_;
	return Mojo::DOM->new( render_profile_content({
		bio => { markdown => $bio, html => '<script>legacy</script>' },
	})->{bio}{html} );
}

my $dom = profile_dom("**Train** & *travel*\n\n- first\n- second\n\n[Rail](https://example.org/?x=1&y=2)");
is $dom->at('strong')->text, 'Train', 'bold Markdown retained';
is $dom->at('em')->text, 'travel', 'italic Markdown retained';
is $dom->find('li')->size, 2, 'lists retained';
is $dom->at('a')->attr('href'), 'https://example.org/?x=1&y=2', 'HTTP link and query retained';
like $dom->all_text, qr/Train & travel/, 'text entities render once';

$dom = profile_dom('<b>literal</b> <img src=x onerror=alert(1)>');
is $dom->find('b, img, script')->size, 0, 'raw HTML and stored legacy HTML not emitted';
like $dom->all_text, qr/<b>literal<\/b>/, 'raw markup remains text';

for my $url ('javascript:alert(1)', 'JaVaScRiPt:alert(1)', 'data:text/html,test',
	'//example.org', 'java&#x73;cript:alert(1)', "java\tscript:alert(1)",
	'ftp://example.org') {
	$dom = profile_dom("[unsafe]($url)");
	is $dom->find('a')->size, 0, "unsafe or unsupported bio URL rejected: $url";
}

$dom = profile_dom('![Train](https://example.org/image.png)');
is $dom->find('img')->size, 0, 'remote image not emitted';
like $dom->all_text, qr/Train/, 'image alternative text retained';

my $source = {
	bio => { html => '<script>legacy</script>' },
	metadata => [
		{ key => 'Site', value => {
			markdown => '<b>text</b> [A&B](https://example.org/?x=1&y=2) and [second](http://example.org/)',
			html => '<img src=x onerror=alert(1)>',
		}},
		{ key => 'Old', value => { html => '<script>legacy</script>' } },
		undef,
	],
	journey_templates => [{ name => 'private' }],
};
my $rendered = render_profile_content($source);
is $rendered->{bio}{html}, '', 'legacy HTML alone not trusted';
is $rendered->{metadata}[1]{value}{html}, '', 'legacy metadata HTML alone not trusted';
is scalar @{$rendered->{metadata}}, 2, 'empty metadata records skipped';
ok !exists $rendered->{journey_templates}, 'private templates not exported';
is $source->{metadata}[0]{value}{html}, '<img src=x onerror=alert(1)>', 'source not mutated';

$dom = Mojo::DOM->new($rendered->{metadata}[0]{value}{html});
is $dom->find('a')->size, 2, 'multiple links rendered';
is $dom->at('a')->text, 'A&B', 'link text escaped';
is $dom->at('a')->attr('href'), 'https://example.org/?x=1&y=2', 'metadata URL escaped';
is $dom->at('a')->attr('rel'), 'me', 'profile verification rel retained';
is $dom->find('b, img, script')->size, 0, 'raw and stored HTML not emitted';
like $dom->all_text, qr/<b>text<\/b> A&B and second/, 'text around links preserved';

for my $url ('javascript:alert(1)', 'data:text/html,test', '//example.org',
	'java&#x73;cript:alert(1)', "http://example.org/\nfoo", 'https://example.org\\foo') {
	my $p = render_profile_content({metadata => [{ key => 'URL', value => {
		markdown => "[link]($url)" }}]});
	$dom = Mojo::DOM->new($p->{metadata}[0]{value}{html});
	is $dom->find('a')->size, 0, "unsafe or unsupported metadata URL rejected: $url";
}

my $quoted = render_profile_content({metadata => [{ key => 'URL', value => {
	markdown => '[link](https://example.org/"onclick="test)' }}]});
$dom = Mojo::DOM->new($quoted->{metadata}[0]{value}{html});
is $dom->find('a[onclick]')->size, 0, 'attribute injection blocked';

is_deeply render_profile_content(undef), {bio => {markdown => '', html => ''}, metadata => []}, 'empty profile supported';
done_testing;
