package Plugins::Vibes::Settings;

use strict;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

sub name {
	return Slim::Web::HTTP::CSRF->protectName('PLUGIN_VIBES');
}

sub page {
	return Slim::Web::HTTP::CSRF->protectURI('plugins/Vibes/settings.html');
}

sub prefs {
	return (preferences('plugin.vibes'), qw(server token batch gap minimum maximum seasonal words));
}

1;
