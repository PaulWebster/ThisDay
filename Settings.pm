## SlimServer/LMS/Lyrion PlugIn to show daily music history
# Copyright (C) 2026 Paul Webster
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
# Paul Webster - paul@radionowplaying.com

package Plugins::ThisDay::Settings;

use strict;
use base qw(Slim::Web::Settings);

use utf8;

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);

my $log   = logger('plugin.thisday');
my $prefs = preferences('plugin.thisday');

sub name {
    return Slim::Web::HTTP::CSRF->protectName('PLUGIN_THISDAY');
}

sub page {
    return Slim::Web::HTTP::CSRF->protectURI('plugins/ThisDay/settings/basic.html');
}

sub prefs {
    return ($prefs, qw(libraryOnly hideCauseOfDeath recentDeathDays hideEmptyHomeExtras));
}

sub handler {
    my ($class, $client, $params, $callback, @args) = @_;

    if ($params->{clearCache}) {
        $log->info("Clear Cache triggered from plugin settings");
        Plugins::ThisDay::Plugin->clearCache();
        $params->{warning} = string('PLUGIN_THISDAY_CACHE_CLEARED');
    }

    if ($params->{saveSettings}) {
	$prefs->set('libraryOnly',      $params->{'pref_libraryOnly'}      ? 1 : 0);
	$prefs->set('hideCauseOfDeath', $params->{'pref_hideCauseOfDeath'} ? 1 : 0);
	$prefs->set('hideEmptyHomeExtras', $params->{'pref_hideEmptyHomeExtras'} ? 1 : 0);

	my $days = $params->{'pref_recentDeathDays'};
        $days = 7 unless defined $days && $days =~ /^\d+$/ && $days > 0;
        $prefs->set('recentDeathDays', $days);
	
	if ( Slim::Utils::PluginManager->isEnabled('Plugins::MaterialSkin::Plugin')
          && Plugins::MaterialSkin::Plugin->can('signalHomeExtraUpdate') ) {
            Plugins::MaterialSkin::Plugin->signalHomeExtraUpdate();
        }
    }

    return $class->SUPER::handler($client, $params, $callback, @args);
}

1;

