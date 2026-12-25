package Plugins::SmoothMix::Settings;

use strict;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

my $prefs = preferences('plugin.smoothmix');

sub name {
	return Slim::Web::HTTP::CSRF->protectName('PLUGIN_SMOOTHMIX');
}

sub page {
	return Slim::Web::HTTP::CSRF->protectURI('plugins/SmoothMix/settings/player.html');
}

sub needsClient { 1 }

sub validFor {
	my ($class, $client) = @_;
	return scalar grep { $_ eq 'flc' } $client->formats;
}

sub prefs {
	my ($class, $client) = @_;
	return (Plugins::SmoothMix::Plugin::clientPrefs($client), qw(enabled level target trim crossfade fadetime));
}

1;
