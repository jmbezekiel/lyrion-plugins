package Plugins::SpacedShuffle::Settings;

use strict;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

sub name {
	return Slim::Web::HTTP::CSRF->protectName('PLUGIN_SPACEDSHUFFLE');
}

sub page {
	return Slim::Web::HTTP::CSRF->protectURI('plugins/SpacedShuffle/settings.html');
}

sub prefs {
	return (preferences('plugin.spacedshuffle'), qw(button gap));
}

1;
