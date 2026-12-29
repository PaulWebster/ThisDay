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

package Plugins::ThisDay::Plugin;

use strict;
use base qw(Slim::Plugin::OPMLBased);

use utf8;
use JSON::XS;
use POSIX qw(strftime);
use Plugins::ThisDay::Settings;
use URI::Escape qw(uri_escape_utf8);
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string);
use Slim::Control::XMLBrowser;
use Slim::Utils::Timers;
use Time::Local qw(timelocal timegm);
use Time::HiRes qw(time);
use Digest::SHA1 qw(sha1_hex);

use Slim::Utils::Cache;

use vars qw($VERSION);

my $rnpheaders = {'X-LMS-Plugin-ID' => '${package}','RNP-ver' =>'${pluginname}-${pluginversion}', 'RNP-format' => 'json', 'RNP-serverid' => '${serverid}'};

my @DATA_SOURCES = (
    {
        key         => 'mtd',
        attribution => 'musicthisday.com',
	enabled     => 1,
        normalizer  => \&_normalizeMusicThisDay,
        albums      => {
            method    => 'POST',
            url       => 'http://radionowplaying.com/coversearch/coversearch.php',
            headers   => $rnpheaders,
            post_data => 'thisdayalbums=1&thisdaydate=${date}',
        },
        people      => {
            method    => 'POST',
            url       => 'http://radionowplaying.com/coversearch/coversearch.php',
            headers   => $rnpheaders,
            post_data => 'thisdaypeople=1&thisdaydate=${date}',
        },
    },
    {
        key         => 'wiki_deaths',
        attribution => 'Wikipedia',
	enabled     => 1,
        normalizer  => \&_normalizeWikiDeath,
        people      => {
            method  => 'GET',
            url     => 'http://radionowplaying.com/thisday/data/deaths_${month_padded}_${day_padded}.json',
            headers => {
                'Accept' => 'application/json',
            },
        },
    },
    {
        key         => 'wiki_recent_deaths',
        attribution => 'Wikipedia',
        enabled     => 1,
        normalizer  => \&_normalizeWikiDeath,
        recent_deaths => {
            method  => 'GET',
            url     => 'http://radionowplaying.com/thisday/data/deaths_recent.json',
            headers => {
                'Accept' => 'application/json',
            },
        },
    },
);

my @IGNORED_CAUSES_OF_DEATH = (
    qr/^undisclosed$/i,
    qr/^unknown(?:\s+causes?)?$/i,
);

my $cache = Slim::Utils::Cache->new('thisday', 9);	# second parameter is a version id - increment if cache data content changes in breaking way
my $CACHE_TTL               = 82800; # 23 hours (albums & people)
my $RECENT_DEATHS_CACHE_TTL = 21600; # 6 hours  (recent_deaths)

my %MONTH_NUM_BY_NAME = (
    january   => 1, february => 2, march     => 3, april    => 4,
    may       => 5, june     => 6, july      => 7, august   => 8,
    september => 9, october  => 10, november => 11, december => 12,
);

my @MONTHS = (
    { num => '01', token => 'PLUGIN_THISDAY_MONTH_01', tokenshort => 'PLUGIN_THISDAY_MONTH_01_SHORT', days => 31 },
    { num => '02', token => 'PLUGIN_THISDAY_MONTH_02', tokenshort => 'PLUGIN_THISDAY_MONTH_02_SHORT', days => 29 },
    { num => '03', token => 'PLUGIN_THISDAY_MONTH_03', tokenshort => 'PLUGIN_THISDAY_MONTH_03_SHORT', days => 31 },
    { num => '04', token => 'PLUGIN_THISDAY_MONTH_04', tokenshort => 'PLUGIN_THISDAY_MONTH_04_SHORT', days => 30 },
    { num => '05', token => 'PLUGIN_THISDAY_MONTH_05', tokenshort => 'PLUGIN_THISDAY_MONTH_05_SHORT', days => 31 },
    { num => '06', token => 'PLUGIN_THISDAY_MONTH_06', tokenshort => 'PLUGIN_THISDAY_MONTH_06_SHORT', days => 30 },
    { num => '07', token => 'PLUGIN_THISDAY_MONTH_07', tokenshort => 'PLUGIN_THISDAY_MONTH_07_SHORT', days => 31 },
    { num => '08', token => 'PLUGIN_THISDAY_MONTH_08', tokenshort => 'PLUGIN_THISDAY_MONTH_08_SHORT', days => 31 },
    { num => '09', token => 'PLUGIN_THISDAY_MONTH_09', tokenshort => 'PLUGIN_THISDAY_MONTH_09_SHORT', days => 30 },
    { num => '10', token => 'PLUGIN_THISDAY_MONTH_10', tokenshort => 'PLUGIN_THISDAY_MONTH_10_SHORT', days => 31 },
    { num => '11', token => 'PLUGIN_THISDAY_MONTH_11', tokenshort => 'PLUGIN_THISDAY_MONTH_11_SHORT', days => 30 },
    { num => '12', token => 'PLUGIN_THISDAY_MONTH_12', tokenshort => 'PLUGIN_THISDAY_MONTH_12_SHORT', days => 31 },
);

use constant V_BLANKIFUNMATCHED => 0;
use constant V_NOBLANKIFUNMATCHED => 1;

use constant V_NOURLENCODE => 0;
use constant V_URLENCODE => 1;
use constant V_LIMITEDURLENCODE => 2;	# Replace limited set of characters - for example space to %20

my $productid = 'slimserver';	# Available as keyword substitution ${productid}
my $pluginName = 'thisday';
my $pluginNamePackage = 'ThisDay';
my $g_serverid = 'notcollectedyet';		# collected during plugin initialisation

my $log = Slim::Utils::Log->addLogCategory({
    category     => 'plugin.'.$pluginName,
    defaultLevel => 'INFO',
    description  => 'PLUGIN_THISDAY',
});

my $prefs = preferences('plugin.'.$pluginName);

$prefs->init({
    libraryOnly      => 0,
    hideCauseOfDeath => 0,
    recentDeathDays  => 7,
    hideEmptyHomeExtras => 1,
});

sub preinitPlugin {
	my $class = shift;

	$VERSION = $class->_pluginDataFor('version');
}

sub initPlugin {
    my $class = shift;

    $log->info("Initializing ThisDay plugin");
    
    my $serverprefs = preferences('server');	# server (not plugin) prefs - used below
    $g_serverid = $serverprefs->get('server_uuid');
    if ( !$g_serverid ){
	# unexpected but accept it
	$g_serverid = 'undefined';
    } else {
	$g_serverid = sha1_hex($g_serverid);	# hash it to make it even more anonymous
    }

    Plugins::ThisDay::Settings->new;
    
    Slim::Control::Request::addDispatch(
        ['thisday', 'items', '_index', '_quantity'],
        [0, 1, 1, \&cliRequest]
    );
    
    Slim::Control::Request::addDispatch(
        ['thisdayextra', 'items', '_index', '_quantity'],
        [0, 1, 1, \&cliRequest]
    );
    
    # Slim::Control::Request::addDispatch(
        # ['thisdayextra', 'detail', '_context', '_index', '_quantity'],
        # [0, 1, 1, \&cliRequest]
    # );
    
    Slim::Control::Request::addDispatch(
        ['thisdayextra', 'search', '_index', '_quantity'],
        [0, 1, 1, \&cliSearchRequest]
    );
    
    Slim::Control::Request::addDispatch(
        ['thisdaysearch', 'items', '_index', '_quantity'],
        [0, 1, 1, \&cliSearchRequest]
    );
    
    Slim::Control::Request::addDispatch(
        ['thisdayfeed', 'items', '_index', '_quantity'],
        [0, 1, 1, \&cliFeedRequest]
    );
    
    Slim::Control::Request::addDispatch(
        ['thisdaytoggle', 'items', '_index', '_quantity'],
        [0, 1, 1, \&cliToggleRequest]
    );
    
    Slim::Control::Request::addDispatch(
        ['thisdayservice', 'items', '_index', '_quantity'],
        [0, 1, 1, \&cliServiceRequest]
    );

    Slim::Control::Request::addDispatch(
        ['thisdayservice', 'playlist', '_method'],
        [1, 1, 1, \&cliServiceRequest]
    );

    $class->SUPER::initPlugin(
        feed   => \&handleRootFeed,
        tag    => 'thisday',
        menu   => 'apps',
        is_app => 1,
        weight => 10,
	icon   => 'html/images/years.png',
    );
}

sub postinitPlugin {
    my $class = shift;

    if ( Slim::Utils::PluginManager->isEnabled('Plugins::MaterialSkin::Plugin')
      && Plugins::MaterialSkin::Plugin->can('registerHomeExtra') ) {

        $log->info("MaterialSkin detected; registering Home Extras");

        Plugins::MaterialSkin::Plugin->registerHomeExtra('albums_today', {
            title       => 'PLUGIN_THISDAY_ALBUMS_TITLE',
            subtitle    => 'PLUGIN_THISDAY_ALBUMS_SUB',
            icon        => 'html/images/albums.png',
            needsPlayer => 0,
            handler     => sub { handleHomeExtra('albums', @_) },
        });

        Plugins::MaterialSkin::Plugin->registerHomeExtra('people_today', {
            title       => 'PLUGIN_THISDAY_PEOPLE_TITLE',
            subtitle    => 'PLUGIN_THISDAY_PEOPLE_SUB',
            icon        => 'html/images/artists.png',
            needsPlayer => 0,
            handler     => sub { handleHomeExtra('people', @_) },
        });
	
	Plugins::MaterialSkin::Plugin->registerHomeExtra('recent_deaths', {
            title       => 'PLUGIN_THISDAY_RECENT_DEATHS_TITLE',
            subtitle    => 'PLUGIN_THISDAY_RECENT_DEATHS_SUB',
            icon        => 'html/images/artists.png',
            needsPlayer => 0,
            handler     => sub { handleHomeExtra('recent_deaths', @_) },
        });
	
	_scheduleMidnightRefresh();
    } else {
        $log->debug("MaterialSkin not enabled or registerHomeExtra unavailable");
    }
}


sub shutdownPlugin {
    Slim::Utils::Timers::killTimers(undef, \&_onMidnightRefresh);
}

sub getDisplayName { 'PLUGIN_THISDAY' }


sub handleRootFeed {
    my ($client, $cb, $args) = @_;

    $log->debug("handleRootFeed called");

    my $libOnly     = $prefs->get('libraryOnly') ? 1 : 0;
    my $filterLabel = $libOnly
        ? string('PLUGIN_THISDAY_FILTER_ON')
        : string('PLUGIN_THISDAY_FILTER_OFF');

    $cb->({
        title => string(getDisplayName()),
        items => [
            _buildFeedNavItem(
                string('PLUGIN_THISDAY_ALBUMS_TITLE'),
                'html/images/albums.png',
                'albums',
                undef,
                undef,
                string('PLUGIN_THISDAY_ALBUMS_SUB')
            ),
            _buildFeedNavItem(
                string('PLUGIN_THISDAY_PEOPLE_TITLE'),
                'html/images/artists.png',
                'people',
                undef,
                undef,
                string('PLUGIN_THISDAY_PEOPLE_SUB')
            ),
	    _buildFeedNavItem(
                string('PLUGIN_THISDAY_RECENT_DEATHS_TITLE'),
                'html/images/artists.png',
                'recent_deaths',
                undef,
                undef,
                string('PLUGIN_THISDAY_RECENT_DEATHS_SUB')
            ),
            {
                name  => string('PLUGIN_THISDAY_SELECT_DATE'),
                line1 => string('PLUGIN_THISDAY_SELECT_DATE'),
                line2 => string('PLUGIN_THISDAY_SELECT_DATE_SUB'),
                image => 'html/images/years.png',
                type  => 'link',
                url   => \&_handleSelectMonth,
            },
            {
                name  => $filterLabel,
                line1 => $filterLabel,
                line2 => string('PLUGIN_THISDAY_LIBRARY_ONLY_DESC'),
                image => 'html/images/plugin.png',
                type  => 'link',
                url   => \&_handleToggleLibraryFilter,
                jive  => {
		    window => { title => string(getDisplayName()) },
                    actions => {
                        go => {
                            cmd    => ['thisdaytoggle', 'items'],
                            params => { menu => 1 },
                        },
                    },
                },
            },
        ],
    });
}


sub _handleToggleLibraryFilter {
    my ($client, $cb, $args, $pt) = @_;

    my $newVal = $prefs->get('libraryOnly') ? 0 : 1;
    $prefs->set('libraryOnly', $newVal);

    $log->info("Toggled libraryOnly setting via menu to: $newVal");

    if ( Slim::Utils::PluginManager->isEnabled('Plugins::MaterialSkin::Plugin')
      && Plugins::MaterialSkin::Plugin->can('signalHomeExtraUpdate') ) {
        Plugins::MaterialSkin::Plugin->signalHomeExtraUpdate();
    }

    if ($pt && $pt->{feedType}) {
        return handleFeed($client, $cb, {}, $pt);
    }

    handleRootFeed($client, $cb, {});
}


sub cliServiceRequest {
    my $request = shift;

    Slim::Control::XMLBrowser::cliQuery('thisdayservice', sub {
        my ($client, $cb, $args) = @_;

        my $protocol      = $request->getParam('protocol') || '';
	my $label         = $request->getParam('label') || '';
        my $targetUrl     = $request->getParam('url')   || '';
        my $isContextMenu = $request->getParam('isContextMenu') ? 1 : 0;

        _handleServiceTracks($client, $cb, $args, {
	    protocol      => $protocol,
            label         => $label,
            targetUrl     => $targetUrl,
            isContextMenu => $isContextMenu,
            isCli         => 1,
        });
    }, $request);
}


sub _handleServiceTracks {
    my ($client, $cb, $args, $pt) = @_;

    my $protocol      = ($pt && $pt->{protocol})      || '';
    my $label         = ($pt && $pt->{label})         || '';
    my $targetUrl     = ($pt && $pt->{targetUrl})     || '';
    my $isContextMenu = ($pt && $pt->{isContextMenu}) ? 1 : 0;
    my $isCli         = ($pt && $pt->{isCli})         ? 1 : 0;

    return $cb->({ items => [] }) unless $targetUrl;

    my %serviceParams = (
        menu     => 1,
        protocol => $protocol,
        label    => $label,
        url      => $targetUrl,
    );

    my $buildActionItems = sub {
        return [
            {
                name => string('PLAY'),
                type => 'link',
                jive => {
                    actions => {
                        go => {
                            cmd        => ['thisdayservice', 'playlist', 'play'],
                            params     => \%serviceParams,
                            nextWindow => 'nowPlaying',
                        },
                    },
                },
            },
            {
                name => string('PLAY_NEXT'),
                type => 'link',
                jive => {
                    actions => {
                        go => {
                            cmd    => ['thisdayservice', 'playlist', 'insert'],
                            params => \%serviceParams,
                        },
                    },
                },
            },
            {
                name => string('ADD_TO_END'),
                type => 'link',
                jive => {
                    actions => {
                        go => {
                            cmd    => ['thisdayservice', 'playlist', 'add'],
                            params => \%serviceParams,
                        },
                    },
                },
            },
        ];
    };

    if ($isContextMenu) {
        return $cb->({
            title => $label,
            items => $buildActionItems->(),
        });
    }

    ($protocol) = $targetUrl =~ /^([a-zA-Z0-9+.-]+):/ unless $protocol;
    my $handler = $protocol ? Slim::Player::ProtocolHandlers->handlerForProtocol($protocol) : undef;

    if ($handler && $handler->can('explodePlaylist')) {
        return $handler->explodePlaylist($client, $targetUrl, sub {
            my $tracks = shift || [];
            my @items;

            for my $entry (@$tracks) {
                my $trackUrl   = ref($entry) eq 'HASH' ? ($entry->{url}  || '') : $entry;
                my $trackTitle = ref($entry) eq 'HASH' ? ($entry->{name} || $entry->{title} || '') : '';
                next unless $trackUrl;

                if (!$trackTitle) {
                    my $trackObj = Slim::Schema->objectForUrl({ url => $trackUrl, create => 1 });
                    $trackTitle  = ($trackObj && $trackObj->title) || $trackUrl;
                }

                my $item = {
                    name => $trackTitle,
                    type => 'audio',
                    url  => $trackUrl,
                };
                if (ref($entry) eq 'HASH' && ($entry->{icon} || $entry->{image})) {
                    $item->{image} = $entry->{icon} || $entry->{image};
                }

                push @items, $item;
            }

            if (!@items) {
                return $cb->({
                    title => $label,
                    items => $buildActionItems->(),
                });
            }

            $cb->({
                title => $label,
                items => \@items,
            });
        });
    }

    # Fallback if handler does not implement explodePlaylist
    $cb->({
        title => $label,
        items => $buildActionItems->(),
    });
}


sub cliToggleRequest {
    my $request = shift;

    Slim::Control::XMLBrowser::cliQuery('thisdaytoggle', sub {
        my ($client, $cb, $args) = @_;

        my $feedType  = $request->getParam('feedType');
        my $dateSlug  = $request->getParam('dateSlug');
        my $dateLabel = $request->getParam('dateLabel');

        my $pt = $feedType
            ? { feedType => $feedType, dateSlug => $dateSlug, dateLabel => $dateLabel }
            : undef;

        _handleToggleLibraryFilter($client, $cb, {}, $pt);
    }, $request);
}

my %lastFeedState;

sub handleFeed {
    my ($client, $cb, $args, $pt) = @_;

    my $feedType  = ($pt && $pt->{feedType})  || ($args && $args->{feedType})  || 'albums';
    my $dateSlug  = ($pt && $pt->{dateSlug})  || ($args && $args->{dateSlug})  || strftime('%m-%d', localtime);
    my $dateLabel = ($pt && $pt->{dateLabel}) || ($args && $args->{dateLabel}) || '';

    my $ctrlKey = ($pt && $pt->{ctrlKey}) || _controllerKey($client);
    $lastFeedState{$ctrlKey} = {
        feedType  => $feedType,
        dateSlug  => $dateSlug,
        dateLabel => $dateLabel,
    };

    $log->debug("handleFeed($feedType, $dateSlug) called");

    my $emptyToken = $feedType eq 'people'        ? 'PLUGIN_THISDAY_NO_PEOPLE'
                   : $feedType eq 'recent_deaths' ? 'PLUGIN_THISDAY_NO_RECENT_DEATHS'
                   :                                'PLUGIN_THISDAY_NO_ALBUMS';
    my $titleToken = $feedType eq 'people'        ? 'PLUGIN_THISDAY_PEOPLE_TITLE'
                   : $feedType eq 'recent_deaths' ? 'PLUGIN_THISDAY_RECENT_DEATHS_TITLE'
                   :                                'PLUGIN_THISDAY_ALBUMS_TITLE';
    my $shortType  = $feedType eq 'people'        ? string('PLUGIN_THISDAY_PEOPLE_SHORT')
                   : $feedType eq 'recent_deaths' ? string('PLUGIN_THISDAY_RECENT_DEATHS_TITLE')
                   :                                string('PLUGIN_THISDAY_ALBUMS_SHORT');
    my $menuTitle  = ($dateLabel && $feedType ne 'recent_deaths')
        ? "$shortType ($dateLabel)"
        : string($titleToken);

    my $appendNav = sub {
        my $itemsRef = shift;
        if ($feedType eq 'recent_deaths') {
            my $filterLabel = $prefs->get('libraryOnly')
                ? string('PLUGIN_THISDAY_FILTER_ON')
                : string('PLUGIN_THISDAY_FILTER_OFF');

            unshift @$itemsRef,
                {
                    name        => $filterLabel,
                    title       => string('PLUGIN_THISDAY_RECENT_DEATHS_TITLE'),
                    image       => 'html/images/plugin.png',
                    type        => 'link',
                    url         => \&_handleToggleLibraryFilter,
                    passthrough => [{ feedType => 'recent_deaths', dateSlug => $dateSlug, dateLabel => $dateLabel }],
                    jive        => {
                        actions => {
                            go => {
                                cmd    => ['thisdaytoggle', 'items'],
                                params => {
                                    menu      => 1,
                                    feedType  => 'recent_deaths',
                                    dateSlug  => $dateSlug,
                                    dateLabel => $dateLabel,
                                },
                            },
                        },
                    },
                },
                {
                    name  => string('PLUGIN_THISDAY_BACK_TO_TOP'),
                    title => string(getDisplayName()),
                    image => 'html/images/years.png',
                    type  => 'link',
                    url   => \&handleRootFeed,
                    jive  => {
                        actions => {
                            go => {
                                cmd    => ['thisday', 'items'],
                                params => { menu => 1 },
                            },
                        },
                    },
                },
                {
                    name        => string('PLUGIN_THISDAY_RECENT_DEATHS_TITLE'),
                    image       => 'html/images/artists.png',
                    type        => 'header-basic',
                    url         => \&handleFeed,
                    passthrough => [{ feedType => 'recent_deaths', dateSlug => $dateSlug, dateLabel => $dateLabel }],
                    jive        => {
                        params => {
                            menu      => 1,
                            feedType  => 'recent_deaths',
                            dateSlug  => $dateSlug,
                            dateLabel => $dateLabel,
                        },
                    },
                };
        } else {
            _insertDayNavItems($itemsRef, $feedType, $dateSlug, $dateLabel);
        }
    };


    _fetchTodayData($feedType, sub {
        my ($entries, $errType) = @_;

        if (!defined $entries) {
            my $errToken = ($errType && $errType eq 'rate_limited')
                ? 'PLUGIN_THISDAY_RATE_LIMITED'
                : 'PLUGIN_THISDAY_LOADING_ERROR';
            my @items = ({ name => string($errToken), type => 'text' });
            $appendNav->(\@items);
            return $cb->({
                title => $menuTitle,
                items => \@items,
            });
        }

        if (!@$entries) {
            my @items = ({ name => string($emptyToken), type => 'text' });
            $appendNav->(\@items);
            return $cb->({
                title => $menuTitle,
                items => \@items,
            });
        }

        my @menuItems = map {
            ($feedType eq 'people' || $feedType eq 'recent_deaths')
                ? _buildPersonItem($_, 0, $dateSlug, $feedType)
                : _buildAlbumItem($_, 0, $dateSlug)
        } @$entries;

        $appendNav->(\@menuItems);

        $cb->({
            title => $menuTitle,
            items => \@menuItems,
        });
    }, $dateSlug);
}


sub _controllerKey {
    my ($client, $request) = @_;

    if ($request) {
        my $connId = eval { $request->connectionID };
        return "conn:$connId" if defined $connId && length $connId;

        my $src = eval { $request->source };
        return "src:$src" if defined $src && length $src;
    }

    return ($client && $client->id) ? 'client:' . $client->id : 'default';
}


sub cliFeedRequest {
    my $request = shift;

    Slim::Control::XMLBrowser::cliQuery('thisdayfeed', sub {
        my ($client, $cb, $args) = @_;

        my $ctrlKey = _controllerKey($client, $request);
        my $prev    = $lastFeedState{$ctrlKey} || {};

        my $feedType  = $request->getParam('feedType')  || $prev->{feedType}  || 'albums';
        my $dateSlug  = $request->getParam('dateSlug')  || $prev->{dateSlug}  || strftime('%m-%d', localtime);
        my $dateLabel = defined $request->getParam('dateLabel')
            ? $request->getParam('dateLabel')
            : ($prev->{dateLabel} || '');

        handleFeed($client, $cb, {}, {
            feedType  => $feedType,
            dateSlug  => $dateSlug,
            dateLabel => $dateLabel,
            ctrlKey   => $ctrlKey,
        });
    }, $request);
}


sub _buildFeedNavItem {
    my ($name, $image, $feedType, $dateSlug, $dateLabel, $line2) = @_;

    my %params = (
        menu     => 1,
        feedType => $feedType,
    );
    $params{dateSlug}  = $dateSlug  if defined $dateSlug && length $dateSlug;
    $params{dateLabel} = $dateLabel if defined $dateLabel && length $dateLabel;

    my $shortType = $feedType eq 'people'
        ? string('PLUGIN_THISDAY_PEOPLE_SHORT')
        : string('PLUGIN_THISDAY_ALBUMS_SHORT');
    my $headerTitle = $dateLabel
        ? "$shortType ($dateLabel)"
        : ($feedType eq 'people' ? string('PLUGIN_THISDAY_PEOPLE_TITLE') : string('PLUGIN_THISDAY_ALBUMS_TITLE'));

    my $item = {
        name        => $name,
        title       => $headerTitle,
        image       => $image,
        type        => 'link',
        url         => \&handleFeed,
        passthrough => [{
            feedType  => $feedType,
            dateSlug  => $dateSlug,
            dateLabel => $dateLabel,
        }],
        jive => {
	    title   => $headerTitle,
            actions => {
                go => {
                    cmd    => ['thisdayfeed', 'items'],
                    params => \%params,
                },
            },
        },
    };

    if (defined $line2) {
        $item->{line1} = $name;
        $item->{line2} = $line2;
    }

    return $item;
}


sub handleHomeExtra {
    my ($feedType, $client, $cb, $args) = @_;

    my $index    = $args->{index}    || 0;
    my $quantity = $args->{quantity} || 25;

    $log->debug("handleHomeExtra($feedType) requested (index=$index, quantity=$quantity)");

    my $emptyToken = $feedType eq 'people'        ? 'PLUGIN_THISDAY_NO_PEOPLE'
                   : $feedType eq 'recent_deaths' ? 'PLUGIN_THISDAY_NO_RECENT_DEATHS'
                   :                                'PLUGIN_THISDAY_NO_ALBUMS';
    my $defaultImg = ($feedType eq 'people' || $feedType eq 'recent_deaths')
        ? 'html/images/artists.png'
        : 'html/images/albums.png';

    _fetchTodayData($feedType, sub {
        my $entries = shift;

        if (!defined $entries || !@$entries) {
            if (defined $entries && $prefs->get('hideEmptyHomeExtras')) {
                $log->debug("Hiding empty MaterialSkin Home Extra ($feedType)");
                return $cb->({
                    item_loop => [],
                    count     => 0,
                });
            }

            my $msg = defined $entries
                ? string($emptyToken)
                : string('PLUGIN_THISDAY_LOADING_ERROR');

            $log->info("Returning custom empty/error message to MaterialSkin ($feedType): $msg");

            return $cb->({
                item_loop => [{
                    text  => $msg,
                    icon  => $defaultImg,
                    type  => 'text',
                }],
                count => 1,
            });
        }

        my $total = scalar @$entries;
        my $end   = $index + $quantity - 1;
        $end = $total - 1 if $end >= $total;

        my @slice = ($index <= $end) ? @$entries[$index .. $end] : ();
        my @items = map {
            ($feedType eq 'people' || $feedType eq 'recent_deaths')
                ? _buildPersonItem($_, 1, undef, $feedType)
                : _buildAlbumItem($_, 1)
        } @slice;

        $log->debug("Returning " . scalar(@items) . " of $total $feedType items to MaterialSkin Home Extra");

        $cb->({
            item_loop => \@items,
            count     => $total,
        });
    });
}



my $MIN_FETCH_INTERVAL = 5;   # Minimum seconds between uncached remote fetches
my $DEFAULT_429_WAIT   = 30;  # Default backoff seconds on HTTP 429 if Retry-After is absent
my $nextFetchTime      = 0;
my $rateLimitUntil     = 0;
my %inFlight;                 # Coalesces concurrent requests for the same $cacheKey

sub _fetchTodayData {
    my ($feedType, $cb, $dateSlug) = @_;

    my $targetDate = $dateSlug || strftime('%m-%d', localtime);
    my $cacheKey   = _cacheKeyFor($feedType, $targetDate);

    # 1. Instant return on cache hit (with read-time filters & local portrait enrichment)
    my $cached = _getCache($cacheKey);
    if ($cached && @$cached) {
        $log->debug("Cache hit for $cacheKey (" . scalar(@$cached) . " raw entries)");
        _syncRecentDeathsFromPeople($cached) if $feedType eq 'people';
        return $cb->(_getFilteredEntries($feedType, $targetDate));
    }

    my $now = time();

    # 2. Enforce server-requested 429 backoff window
    if ($now < $rateLimitUntil) {
        my $wait = int($rateLimitUntil - $now + 0.5);
        $log->info("Skipping fetch for $cacheKey; rate-limited for ${wait}s more");
        return $cb->(undef, 'rate_limited');
    }

    # 3. Coalesce duplicate concurrent requests for the same key
    if ($inFlight{$cacheKey}) {
        $log->debug("Coalescing concurrent request for $cacheKey");
        push @{ $inFlight{$cacheKey} }, $cb;
        return;
    }

    # 4. Pace rapid stepping through uncached dates
    if ($now < $nextFetchTime) {
        my $delay     = $nextFetchTime - $now;
        my $scheduled = $nextFetchTime;
        $nextFetchTime += $MIN_FETCH_INTERVAL;

        $log->info(sprintf("Throttling uncached fetch for %s by %.2fs", $cacheKey, $delay));
        $inFlight{$cacheKey} = [$cb];

        Slim::Utils::Timers::setTimer(undef, $scheduled, sub {
            # If user navigated away or cache was populated in the meantime, resolve immediately
            my $callbacks = delete $inFlight{$cacheKey} || [];
            return unless @$callbacks;

            if (time() < $rateLimitUntil) {
                for my $fn (@$callbacks) {
                    $fn->(undef, 'rate_limited');
                }
                return;
            }

            $inFlight{$cacheKey} = $callbacks;
            _doHttpFetch($feedType, $targetDate, $cacheKey);
        });
        return;
    }

    $nextFetchTime       = $now + $MIN_FETCH_INTERVAL;
    $inFlight{$cacheKey} = [$cb];
    _doHttpFetch($feedType, $targetDate, $cacheKey);
}


sub _doHttpFetch {
    my ($feedType, $targetDate, $cacheKey) = @_;

    my $finishCallbacks = sub {
        my ($result, $errType) = @_;
        my %checked;
        my $daysFiltered = defined $result       ? _applyRecentDaysFilter($feedType, $result)          : undef;
        my $enriched     = defined $daysFiltered ? _enrichWithLocalImages($feedType, $daysFiltered, \%checked) : undef;
        my $filtered  = defined $enriched ? _applyLibraryFilter($feedType, $enriched, \%checked) : undef;
        my $callbacks = delete $inFlight{$cacheKey} || [];
        for my $fn (@$callbacks) {
            $fn->($filtered, $errType);
        }
    };


    my @activeSources = grep { (!exists $_->{enabled} || $_->{enabled}) && $_->{$feedType} } @DATA_SOURCES;

    if (!@activeSources) {
        $log->warn("No data sources configured for feedType '$feedType'");
        return $finishCallbacks->([]);
    }

    my $pending    = scalar @activeSources;
    my $anySuccess = 0;
    my $lastErr    = 'error';
    my @resultsByIdx;

    my $onSourceDone = sub {
        return if --$pending > 0;

        if (!$anySuccess) {
            return $finishCallbacks->(undef, $lastErr);
        }

        my $merged = _mergeEntries($feedType, \@resultsByIdx, $targetDate);
        if ($feedType eq 'people') {
            $merged = _sortPeopleEntries($merged, $targetDate);
        } elsif ($feedType eq 'recent_deaths') {
            $merged = [
                sort {
                    ($b->{dead_day_num} || 0) <=> ($a->{dead_day_num} || 0)
                    || lc($a->{name} || '') cmp lc($b->{name} || '')
                } @$merged
            ];
        } else {
            $merged = _sortAlbumEntries($merged);
        }

        if (@$merged) {
            _setCache($cacheKey, $merged);
            $log->info("Cached " . scalar(@$merged) . " merged $feedType entries under $cacheKey");
            _syncRecentDeathsFromPeople($merged) if $feedType eq 'people';
        } else {
            $log->info("No $feedType entries returned for $cacheKey; skipping cache");
        }


        $finishCallbacks->($merged);
    };

    for my $idx (0 .. $#activeSources) {
        my $src      = $activeSources[$idx];
        my $spec     = $src->{$feedType};
        my $method   = uc($spec->{method} || ($spec->{post_data} ? 'POST' : 'GET'));
        my $url      = _expandSourceTemplate($spec->{url}, $targetDate);
        my $postData = _expandSourceTemplate($spec->{post_data}, $targetDate);

        my %reqHeaders;
        if ($spec->{headers} && ref $spec->{headers} eq 'HASH') {
            for my $hKey (keys %{ $spec->{headers} }) {
                $reqHeaders{$hKey} = _expandSourceTemplate($spec->{headers}->{$hKey}, $targetDate);
            }
        }

        $log->info("Fetching $feedType ($src->{key}) for $targetDate via $method $url");

        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                my $http = shift;
                my $code = $http->code || 200;

                if ($code == 429) {
                    my $retryAfter = $http->headers->header('Retry-After');
                    my $wait = ($retryAfter && $retryAfter =~ /^\d+$/) ? $retryAfter : $DEFAULT_429_WAIT;
                    $rateLimitUntil = time() + $wait;
                    $log->warn("HTTP 429 from source '$src->{key}' for $cacheKey; backing off ${wait}s");
                    $lastErr = 'rate_limited';
                    return $onSourceDone->();
                }

                my $data = eval { decode_json($http->content) };
                if ($@ || ref $data ne 'ARRAY') {
                    $log->error("Failed to decode JSON from '$src->{key}' ($cacheKey): $@");
                    return $onSourceDone->();
                }

                $anySuccess = 1;
                $resultsByIdx[$idx] = _deduplicateEntries($feedType, $data, $src);
                $onSourceDone->();
            },
            sub {
                my ($http, $error) = @_;
                my $code = ($http && $http->can('code')) ? ($http->code || 0) : 0;

                if ($code == 429 || ($error && $error =~ /\b429\b/)) {
                    my $retryAfter = ($http && $http->can('headers') && $http->headers)
                        ? $http->headers->header('Retry-After')
                        : undef;
                    my $wait = ($retryAfter && $retryAfter =~ /^\d+$/) ? $retryAfter : $DEFAULT_429_WAIT;
                    $rateLimitUntil = time() + $wait;
                    $log->warn("HTTP 429 error from '$src->{key}' ($error); backing off ${wait}s");
                    $lastErr = 'rate_limited';
                } else {
                    $log->warn("HTTP error from source '$src->{key}' ($url): $error");
                }
                $onSourceDone->();
            },
            { timeout => 15 }
        );

        if ($method eq 'POST') {
            $reqHeaders{'Content-Type'} ||= substr($postData, 0, 1) eq '{'
                ? 'application/json'
                : 'application/x-www-form-urlencoded; charset=UTF-8';
            $http->post($url, %reqHeaders, $postData);
        } else {
            $http->get($url, %reqHeaders);
        }
    }
}


sub _deduplicateEntries {
    my ($feedType, $rows, $src) = @_;
    my %seen;
    my @ordered;

    my $sourceKey   = ($src && $src->{key})         || 'mtd';
    my $attribution = ($src && $src->{attribution}) || 'musicthisday.com';
    my $normalizer  = ($src && $src->{normalizer})  || \&_normalizeEntry;

    $log->debug("Normalizing and deduplicating " . scalar(@$rows) . " raw JSON rows for $feedType ($sourceKey)");

    for my $rawRow (@$rows) {
        my $norm = $normalizer->($feedType, $rawRow, $attribution, $sourceKey) || next;
	$log->debug("Normalized row: " . ($norm ? "id=" . ($norm->{id} // 'undef') . ", title=" . ($norm->{title} // $norm->{name} // 'undef') : "UNDEF"));
	_finalizeNormalizedRecord($feedType, $norm);
        my $id   = $norm->{id};

        if (!$seen{$id}) {
            $seen{$id} = $norm;
            push @ordered, $seen{$id};
        } else {
            my $label = $norm->{title} || $norm->{name} || $id;
            $log->debug("Merging duplicate entry for $feedType ID $id ($label)");
            for my $listKey (keys %{ $norm->{_lists} }) {
                $seen{$id}->{_lists}->{$listKey} ||= $norm->{_lists}->{$listKey};
            }
        }
    }

    return \@ordered;
}


sub _syncRecentDeathsFromPeople {
    my ($peopleEntries) = @_;
    return unless $peopleEntries && @$peopleEntries;

    my $recentCached = _getCache('recent_deaths');
    return unless $recentCached && ref $recentCached eq 'ARRAY';

    my $maxDays = $prefs->get('recentDeathDays');
    $maxDays = 7 unless defined $maxDays && $maxDays =~ /^\d+$/ && $maxDays > 0;

    my (undef, undef, undef, $tDay, $tMon, $tYear) = localtime();
    my $todayDayNum = _ymdToDayNum($tYear + 1900, $tMon + 1, $tDay);

    my @candidates = grep {
        defined $_->{dead_day_num}
        && ($todayDayNum - $_->{dead_day_num}) >= 0
        && ($todayDayNum - $_->{dead_day_num}) <= $maxDays
    } @$peopleEntries;

    return unless @candidates;

    # Shallow-clone existing cached entries so we never mutate shared references unexpectedly
    my @updated = map { { %$_ } } @$recentCached;
    my %byNormKey;
    for my $person (@updated) {
        for my $cand ($person->{name}, $person->{aka}) {
            next unless defined $cand && length $cand;
            my $norm = Slim::Utils::Text::ignoreCase($cand, 1);
            push @{ $byNormKey{$norm} }, $person if defined $norm && length $norm;
        }
    }

    my $changed = 0;

    for my $item (@candidates) {
        my $target;
        for my $cand ($item->{name}, $item->{aka}) {
            next unless defined $cand && length $cand;
            my $norm    = Slim::Utils::Text::ignoreCase($cand, 1);
            my $matches = ($norm && $byNormKey{$norm}) ? $byNormKey{$norm} : [];

            ($target) = grep {
                my $mYear = ($_->{dead} || '') =~ /(\d{4})/ ? $1 : '';
                my $sYear = ($item->{dead} || '') =~ /(\d{4})/ ? $1 : '';
                !$mYear || !$sYear || $mYear eq $sYear;
            } @$matches;
            last if $target;
        }

        if ($target) {
            # Update missing fields and refresh description/picture if the day feed has newer details
            for my $field (qw(dead dead_slug dead_day_num dead_place dead_cause age_at_death wiki_url picture description band aka genre)) {
                if (defined $item->{$field} && length $item->{$field} && ($target->{$field} || '') ne $item->{$field}) {
                    $target->{$field} = $item->{$field};
                    $changed = 1;
                }
            }
            for my $src (@{ $item->{sources} || [] }) {
                unless (grep { $_ eq $src } @{ $target->{sources} || [] }) {
                    push @{ $target->{sources} }, $src;
                    $changed = 1;
                }
            }
        } else {
            my $copy = { %$item };
            push @updated, $copy;
            for my $cand ($copy->{name}, $copy->{aka}) {
                next unless defined $cand && length $cand;
                my $norm = Slim::Utils::Text::ignoreCase($cand, 1);
                push @{ $byNormKey{$norm} }, $copy if defined $norm && length $norm;
            }
            $changed = 1;
        }
    }

    return unless $changed;

    @updated = sort {
        ($b->{dead_day_num} || 0) <=> ($a->{dead_day_num} || 0)
        || lc($a->{name} || '') cmp lc($b->{name} || '')
    } @updated;

    _setCache('recent_deaths', \@updated);
    $log->info("Updated cached recent_deaths with fresh entries from people feed");

    if ( Slim::Utils::PluginManager->isEnabled('Plugins::MaterialSkin::Plugin')
      && Plugins::MaterialSkin::Plugin->can('signalHomeExtraUpdate') ) {
        Plugins::MaterialSkin::Plugin->signalHomeExtraUpdate();
    }
}

sub _sortAlbumEntries {
    my ($entries) = @_;
    return [] unless $entries && @$entries;

    my @sorted = sort {
        ($b->{importance} || 0) <=> ($a->{importance} || 0)
        || ($a->{release_date} || '') cmp ($b->{release_date} || '')
    } @$entries;

    return \@sorted;
}


sub _normalizeEntry {
    my ($feedType, $row, $source, $sourceKey) = @_;
    return undef unless $row && ref $row eq 'HASH';

    $source    ||= 'musicthisday.com';
    $sourceKey ||= 'mtd';

    if ($sourceKey eq 'wiki_deaths') {
        return _normalizeWikiDeath($feedType, $row, $source || 'Wikipedia', $sourceKey);
    }

    return _normalizeMusicThisDay($feedType, $row, $source || 'musicthisday.com', $sourceKey);
}


sub _newNormalizedRecord {
    my ($feedType, $rawId, $source, $sourceKey) = @_;
    return undef unless defined $rawId && length $rawId;

    $source    ||= 'unknown';
    $sourceKey ||= 'src';

    my $normId = ($rawId =~ /^${sourceKey}:/) ? $rawId : "${sourceKey}:$rawId";

    my $base = {
        id          => $normId,
        source      => $source,
        sources     => [$source],
	source_urls => {},
        importance  => 0,
        picture     => '',
        description => '',
        spotify     => '',
        youtube     => '',
        _lists      => {},
    };

    if ($feedType eq 'people' || $feedType eq 'recent_deaths') {
        return {
            %$base,
            name           => '',
            aka            => '',
            band           => '',
            genre          => '',
            birth_date     => '',
            born           => '',
            born_slug      => '',
            born_place     => '',
	    born_day_num   => undef,
            dead           => '',
            dead_slug      => '',
            dead_place     => '',
            dead_cause     => '',
	    dead_day_num   => undef,
            age_at_death   => '',
            affiliations   => [],
            attributions   => [],
            wiki_url       => '',
            rock_hall_year => '',
            rock_hall_as   => '',
        };
    }

    return {
        %$base,
        title        => '',
        artist       => '',
        aka          => '',
        release_date => '',
        released     => '',
        label        => '',
        producer     => '',
    };
}


sub _parseFlexDate {
    my $str = shift;
    return () unless defined $str && length $str;

    # Strip optional leading "c." / "circa" prefix (e.g. "c. October 2, 2017")
    $str =~ s/^\s*(?:circa|c\.)\s*//i;

    if ($str =~ /^(\d{4})-(\d{2})-(\d{2})/) {
        return (int($1), int($2), int($3));
    }
    if ($str =~ /^\s*([A-Za-z]+)\s+(\d{1,2}),\s*(\d{4})\s*$/) {
        my $m = $MONTH_NUM_BY_NAME{lc($1)} || return ();
        return (int($3), $m, int($2));
    }
    return ();
}


sub _finalizeNormalizedRecord {
    my ($feedType, $norm) = @_;
    return $norm unless $norm && ($feedType eq 'people' || $feedType eq 'recent_deaths');

    my ($bY, $bM, $bD) = _parseFlexDate($norm->{birth_date} || $norm->{born});
    if ($bY && $bM && $bD) {
        $norm->{born_slug}    ||= sprintf('%02d-%02d', $bM, $bD);
        $norm->{birth_date}   ||= sprintf('%04d-%02d-%02d', $bY, $bM, $bD);
        $norm->{born_day_num} ||= _ymdToDayNum($bY, $bM, $bD);
    }

    my ($dY, $dM, $dD) = _parseFlexDate($norm->{dead});
    if ($dY && $dM && $dD) {
        $norm->{dead_slug}    ||= sprintf('%02d-%02d', $dM, $dD);
        $norm->{dead_day_num} ||= _ymdToDayNum($dY, $dM, $dD);
    }

    if (!$norm->{age_at_death} && $bY && $bM && $bD && $dY && $dM && $dD) {
        my $age = $dY - $bY;
        $age-- if ($dM < $bM) || ($dM == $bM && $dD < $bD);
        $norm->{age_at_death} = $age if $age >= 0;
    }

    return $norm;
}


sub _normalizeMusicThisDay {
    my ($feedType, $row, $source, $sourceKey) = @_;
    return undef unless $row && ref $row eq 'HASH';

    $source    ||= string('PLUGIN_THISDAY_DEFAULTSOURCE');
    $sourceKey ||= 'mtd';

    my $rawId = $row->{id} || $row->{slug} || $row->{album} || $row->{title} || $row->{name} || '';
    my $norm  = _newNormalizedRecord($feedType, $rawId, $source, $sourceKey) || return undef;

    my $mtdUrl = $row->{url} || 'https://musicthisday.com';
    $norm->{source_urls}->{$source} = $mtdUrl;

    if ($row->{wiki} && $row->{wiki} =~ m{^https?://}i) {
        my $wikiLabel = _labelForUrl($row->{wiki});
        _addRecordSource($norm, $wikiLabel, $row->{wiki});
    }

    $norm->{importance}  = $row->{importance}  || 0;
    $norm->{description} = $row->{description} || '';
    $norm->{picture}     = _fixWikimediaUrl($row->{picture}) || '';
    $norm->{spotify}     = $row->{spotify}     || '';
    $norm->{youtube}     = $row->{youtube}     || '';

    my $addList = sub {
        my ($listName, $rawPage) = @_;
        return unless defined $listName && length $listName;

        my $listUrl = '';
        if (defined $rawPage && length $rawPage) {
            (my $page = $rawPage) =~ s/^\s+|\s+$//g;
            if ($page =~ m{^https?://}i) {
                $listUrl = $page;
            } elsif (length $page) {
                $page =~ s{^/+}{};
                $listUrl = 'https://musicthisday.com' . '/' . $page;
            }
        }
        $norm->{_lists}->{$listName} ||= $listUrl;
    };

    $addList->($row->{list_name},          $row->{list_page})          if $row->{list_name};
    $addList->($row->{list_unranked_name}, $row->{list_unranked_page}) if $row->{list_unranked_name};

    if ($row->{lists} && ref $row->{lists} eq 'ARRAY') {
        for my $listEntry (@{ $row->{lists} }) {
            if (ref($listEntry) eq 'HASH') {
                $addList->($listEntry->{list_name} || $listEntry->{name}, $listEntry->{list_page});
                $addList->($listEntry->{list_unranked_name}, $listEntry->{list_unranked_page});
            } else {
                $addList->($listEntry, '');
            }
        }
    }

    if ($feedType eq 'people') {
        $norm->{name}           = $row->{name} || '';
        $norm->{aka}            = $row->{aka} || '';
        $norm->{band}           = $row->{band} || '';
        $norm->{genre}          = $row->{genre} || '';
        $norm->{birth_date}     = $row->{birth_date} || '';
        $norm->{born}           = $row->{born} || '';
        $norm->{born_slug}      = $row->{born_slug} || '';
        $norm->{born_place}     = $row->{born_place} || '';
        $norm->{dead}           = $row->{dead} || '';
        $norm->{dead_slug}      = $row->{dead_slug} || '';
        $norm->{rock_hall_year} = $row->{rock_hall_year} || '';
        $norm->{rock_hall_as}   = $row->{rock_hall_as} || '';
    } else {
        $norm->{title}        = $row->{album} || '';
        $norm->{artist}       = $row->{artist} || '';
        $norm->{aka}          = $row->{aka} || '';
        $norm->{release_date} = $row->{album_release_date} || '';
        $norm->{released}     = $row->{album_released} || '';
        $norm->{label}        = $row->{label} || '';
        $norm->{producer}     = $row->{producer} || '';
    }

    return $norm;
}


sub _normalizeWikiDeath {
    my ($feedType, $row, $source, $sourceKey) = @_;
    return undef unless $row && ref $row eq 'HASH' && $row->{name};

    my $rawId;
    if ($row->{url} && $row->{url} =~ m{/wiki/([^?#]+)}) {
        $rawId = $1;
    } else {
        ($rawId = lc($row->{name})) =~ s/[^a-z0-9]+/_/g;
        $rawId .= '_' . ($row->{date_of_death} || '');
    }

    my $norm = _newNormalizedRecord($feedType, $rawId, $source, $sourceKey) || return undef;

     my $cause = '';
    if (($row->{text1} || '') =~ /^Cause of death\s*\|?\s*(.+)$/i) {
        my $rawCause = $1;
        $rawCause =~ s/<ref\b.*$//i;
        $rawCause =~ s/^\s+|\s+$//g;

        if (length $rawCause && !grep { $rawCause =~ $_ } @IGNORED_CAUSES_OF_DEATH) {
            $cause = $rawCause;
        }
    }

    my $age = '';
    if (($row->{text2} || '') =~ /\bage\s+(\d+)/i) {
        $age = $1;
    }

    my @affiliations = ref $row->{affiliations} eq 'ARRAY' ? @{ $row->{affiliations} } : ();

    $norm->{name}           = $row->{name};
    $norm->{description}    = $row->{wiki_intro} || $row->{description} || '';
    $norm->{band}           = join(', ', grep { length $_ } map { $_->{name} || '' } @affiliations);
    $norm->{dead}           = $row->{date_of_death} || '';
    $norm->{dead_place}     = $row->{location} || '';
    $norm->{dead_cause}     = $cause;
    $norm->{age_at_death}   = $age;
    $norm->{affiliations}   = \@affiliations;
    $norm->{attributions}   = ref $row->{attributions} eq 'ARRAY' ? $row->{attributions} : [];
    $norm->{wiki_url}       = $row->{url} || '';
    if ($source && $norm->{wiki_url}) {
        $norm->{source_urls}->{$source} = $norm->{wiki_url};
    }
    $norm->{picture}        = _fixWikimediaUrl($row->{picture}) || '';

    return $norm;
}


sub _mergePeopleSources {
    my ($masterList, $secondaryList) = @_;

    my %byNormName;
    for my $person (@$masterList) {
        for my $candidate ($person->{name}, $person->{aka}) {
            next unless defined $candidate && length $candidate;
            my $key = Slim::Utils::Text::ignoreCase($candidate, 1);
            push @{ $byNormName{$key} }, $person if defined $key && length $key;
        }
    }

    my @merged = @$masterList;

    for my $sec (@$secondaryList) {
        my $key     = Slim::Utils::Text::ignoreCase($sec->{name}, 1);
        my $matches = ($key && $byNormName{$key}) ? $byNormName{$key} : [];

        my ($target) = grep {
            my $mYear = ($_->{dead} || '') =~ /(\d{4})/ ? $1 : '';
            my $sYear = ($sec->{dead} || '') =~ /(\d{4})/ ? $1 : '';
            !$mYear || !$sYear || $mYear eq $sYear;
        } @$matches;

        if ($target) {
            $log->debug("Augmenting master record '$target->{name}' with Wikipedia death data");
            _augmentPersonRecord($target, $sec);
        } else {
            $log->debug("Adding new person from Wikipedia deaths: '$sec->{name}'");
            push @merged, $sec;
        }
    }

    return \@merged;
}


sub _sortPeopleEntries {
    my ($entries, $targetDate) = @_;
    return [] unless $entries && @$entries;

    my @sorted = sort {
        ($b->{importance} || 0) <=> ($a->{importance} || 0)
        || ($a->{birth_date} || '') cmp ($b->{birth_date} || '')
    } @$entries;

    if ($targetDate) {
        my (@recentDeaths, @others);
        for my $entry (@sorted) {
            if (_isRecentDeathOnDate($entry, $targetDate)) {
                $log->debug("Promoting recently deceased artist to top: $entry->{name}");
                push @recentDeaths, $entry;
            } else {
                push @others, $entry;
            }
        }
        @sorted = (@recentDeaths, @others) if @recentDeaths;
    }

    return \@sorted;
}


sub _augmentPersonRecord {
    my ($master, $sec) = @_;

    push @{ $master->{sources} }, $sec->{source}
        unless grep { $_ eq $sec->{source} } @{ $master->{sources} || [] };

    $master->{dead}         ||= $sec->{dead};
    $master->{dead_slug}    ||= $sec->{dead_slug};
    $master->{dead_day_num} ||= $sec->{dead_day_num};
    $master->{dead_place}   ||= $sec->{dead_place};
    $master->{dead_cause}   ||= $sec->{dead_cause};
    $master->{age_at_death} ||= $sec->{age_at_death};
    $master->{wiki_url}     ||= $sec->{wiki_url};
    $master->{description}  ||= $sec->{description};
    $master->{band}         ||= $sec->{band};
    
    if ($sec->{_lists} && ref $sec->{_lists} eq 'HASH') {
        for my $listName (keys %{ $sec->{_lists} }) {
            $master->{_lists}->{$listName} ||= $sec->{_lists}->{$listName};
        }
    }
    
    if ($sec->{source_urls} && ref $sec->{source_urls} eq 'HASH') {
        for my $srcName (keys %{ $sec->{source_urls} }) {
            $master->{source_urls}->{$srcName} ||= $sec->{source_urls}->{$srcName};
        }
    }



    if (@{ $sec->{affiliations} || [] }) {
        $master->{affiliations} = $sec->{affiliations};
    }
    if (@{ $sec->{attributions} || [] }) {
        push @{ $master->{attributions} }, @{ $sec->{attributions} };
    }
}


sub _augmentAlbumRecord {
    my ($master, $sec) = @_;

    my $secSource = $sec->{source};
    if ($secSource && !grep { $_ eq $secSource } @{ $master->{sources} || [] }) {
        push @{ $master->{sources} }, $secSource;
    }

    $master->{aka}          ||= $sec->{aka};
    $master->{release_date} ||= $sec->{release_date};
    $master->{released}     ||= $sec->{released};
    $master->{label}        ||= $sec->{label};
    $master->{producer}     ||= $sec->{producer};
    $master->{picture}      ||= $sec->{picture};
    $master->{description}  ||= $sec->{description};
    $master->{spotify}      ||= $sec->{spotify};
    $master->{youtube}      ||= $sec->{youtube};
    
    if ($sec->{source_urls} && ref $sec->{source_urls} eq 'HASH') {
        for my $srcName (keys %{ $sec->{source_urls} }) {
            $master->{source_urls}->{$srcName} ||= $sec->{source_urls}->{$srcName};
        }
    }

    if ($sec->{_lists} && ref $sec->{_lists} eq 'HASH') {
        for my $listName (keys %{ $sec->{_lists} }) {
            $master->{_lists}->{$listName} ||= $sec->{_lists}->{$listName};
        }
    }

}

sub _enrichWithLocalImages {
    my ($feedType, $entries, $checkedRef) = @_;
    return $entries unless $entries && @$entries;

    $checkedRef ||= {};
    my @result;

    for my $entry (@$entries) {
        if ($entry->{picture}) {
            push @result, $entry;
            next;
        }

        my @candidates;
        if ($feedType eq 'people' || $feedType eq 'recent_deaths') {
            push @candidates, $entry->{aka}  if $entry->{aka};
            push @candidates, $entry->{name} if $entry->{name};
            if ($entry->{band}) {
                push @candidates, grep { length $_ } split(/\s*[,;]\s*/, $entry->{band});
            }
        } else {
            push @candidates, $entry->{aka}    if $entry->{aka};
            push @candidates, $entry->{artist} if $entry->{artist};
        }

        my $foundImg = '';
        for my $cand (@candidates) {
            my $info = _lookupContributor($cand, $checkedRef);
            if ($info && $info->{image}) {
                $foundImg = $info->{image};
                last;
            }
        }

        if ($foundImg) {
            my $label = $entry->{title} || $entry->{name} || $entry->{id};
            $log->debug("Enriched missing picture for '$label' from local library: $foundImg");
            push @result, { %$entry, picture => $foundImg };
        } else {
            push @result, $entry;
        }
    }

    return \@result;
}


sub _isRecentDeathOnDate {
    my ($person, $targetDate) = @_;
    return 0 unless $person && $targetDate && ($person->{dead_slug} || '') eq $targetDate;
    return 0 unless defined $person->{dead_day_num};

    my (undef, undef, undef, $tDay, $tMon, $tYear) = localtime();
    my $todayDayNum = _ymdToDayNum($tYear + 1900, $tMon + 1, $tDay);

    my $ageDays  = $todayDayNum - $person->{dead_day_num};
    my $isRecent = ($ageDays >= 0 && $ageDays <= 366) ? 1 : 0;

    $log->debug(sprintf(
        "_isRecentDeathOnDate: %s (dead='%s', targetDate=%s, ago=%d days) -> %s",
        $person->{name} || 'Unknown', $person->{dead} || '', $targetDate, $ageDays,
        $isRecent ? 'RECENT (promote)' : 'NOT recent'
    ));

    return $isRecent;
}


sub _isEntryInLibrary {
    my ($feedType, $entry, $checkedRef) = @_;

    my @candidates;

    if ($feedType eq 'people' || $feedType eq 'recent_deaths') {
        push @candidates, $entry->{aka}  if $entry->{aka};
        push @candidates, $entry->{name} if $entry->{name};
        if ($entry->{band}) {
            push @candidates, grep { length $_ } split(/\s*[,;]\s*/, $entry->{band});
        }
    } else {
        push @candidates, $entry->{aka}    if $entry->{aka};
        push @candidates, $entry->{artist} if $entry->{artist};
    }

    for my $candidate (@candidates) {
        if (_contributorExists($candidate, $checkedRef)) {
            $log->debug("Library match found for '$candidate'");
            return 1;
        }
    }

    $log->debug("No library match for $feedType ID $entry->{id} (" . join(', ', @candidates) . ")");
    return 0;
}


sub _applyLibraryFilter {
    my ($feedType, $entries, $checkedRef) = @_;
    return $entries unless $entries && $prefs->get('libraryOnly');

    $checkedRef ||= {};
    my $before  = scalar @$entries;
    my @filtered = grep { _isEntryInLibrary($feedType, $_, $checkedRef) } @$entries;

    $log->debug("Library filter active ($feedType): kept " . scalar(@filtered) . " of $before entries");
    return \@filtered;
}


sub _applyRecentDaysFilter {
    my ($feedType, $entries) = @_;
    return $entries unless $entries && $feedType eq 'recent_deaths';

    my $maxDays = $prefs->get('recentDeathDays');
    $maxDays = 7 unless defined $maxDays && $maxDays =~ /^\d+$/ && $maxDays > 0;

    my (undef, undef, undef, $tDay, $tMon, $tYear) = localtime();
    my $todayDayNum = _ymdToDayNum($tYear + 1900, $tMon + 1, $tDay);

    my @filtered = grep {
        defined $_->{dead_day_num}
        && ($todayDayNum - $_->{dead_day_num}) >= 0
        && ($todayDayNum - $_->{dead_day_num}) <= $maxDays
    } @$entries;

    $log->debug("Recent deaths filter (${maxDays}d): kept " . scalar(@filtered) . " of " . scalar(@$entries) . " entries");
    return \@filtered;
}


sub _lookupContributor {
    my ($name, $checkedRef) = @_;
    return undef unless defined $name && length $name;

    my $normalized = Slim::Utils::Text::ignoreCase($name, 1);
    return undef unless defined $normalized && length $normalized;

    return $checkedRef->{$normalized} if $checkedRef && exists $checkedRef->{$normalized};

    my $info = {
        exists => 0,
        image  => '',
    };

    my $rs = Slim::Schema->search('Contributor', {
        namesearch => $normalized,
    });

    if ($rs && (my $contributor = $rs->first)) {
        $info->{exists} = 1;
        if ($contributor->can('portraitid') && $contributor->portraitid) {
            $info->{image} = '/contributor/' . $contributor->portraitid . '/image';
        }
    }

    $checkedRef->{$normalized} = $info if $checkedRef;
    return $info;
}

sub _contributorExists {
    my ($name, $checkedRef) = @_;
    my $info = _lookupContributor($name, $checkedRef);
    return ($info && $info->{exists}) ? 1 : 0;
}


sub _buildSearchMenuItem {
    my ($label, $query, $img, $matchArtist) = @_;

    my $pt = { query => $query };
    $pt->{matchArtist} = $matchArtist if defined $matchArtist && length $matchArtist;

    return {
        name        => $label,
        image       => $img,
        type        => 'link',
        url         => \&_handleLibrarySearch,
        passthrough => [$pt],
    };
}


sub _buildAlbumItem {
    my ($album, $isHomeExtra, $dateSlug) = @_;
    my $targetDate = $dateSlug || strftime('%m-%d', localtime);

    my $artist = $album->{artist} || string('PLUGIN_THISDAY_UNKNOWN_ARTIST');
    $artist .= " ($album->{aka})" if $album->{aka};

    my ($year) = ($album->{release_date} || '') =~ /^(\d{4})/;
    my $title  = $album->{title}  || string('PLUGIN_THISDAY_UNKNOWN_ALBUM');
    my $sub    = $year ? "$artist ($year)" : $artist;
    my $img    = $album->{picture} || 'html/images/albums.png';

    if ($isHomeExtra) {
        my $proxyIcon = ($img =~ m{^https?://})
            ? '/imageproxy/' . uri_escape_utf8($img) . '/image.jpg'
            : $img;

        return {
            text      => "$title\n$sub",
            icon      => $proxyIcon,
            type      => 'link',
            addAction => 'go',
            actions   => {
                go => {
                    cmd    => ['thisdayextra', 'items'],
                    params => {
                        menu => "thisdayextra:albums:$targetDate:$album->{id}",
                    },
                },
            },
        };
    }

    return {
        name        => "$title - $sub",
        line1       => $title,
        line2       => $sub,
        image       => $img,
        type        => 'link',
        url         => \&_handleAlbumDetail,
        passthrough => [{ id => $album->{id}, dateSlug => $targetDate }],
        jive        => {
            actions => {
                go => {
                    cmd    => ['thisdayextra', 'items'],
                    params => {
                        menu => "thisdayextra:albums:$targetDate:$album->{id}",
                    },
                },
            },
        },
    };
}


sub _handleAlbumDetail {
    my ($client, $cb, $args, $pt) = @_;
    my $id       = ($pt && $pt->{id})       || ($args && $args->{id});
    my $dateSlug = ($pt && $pt->{dateSlug}) || ($args && $args->{dateSlug}) || strftime('%m-%d', localtime);

    my $entries = _getFilteredEntries('albums', $dateSlug);
    my ($album) = defined $id
        ? grep { ($_->{id} || '') eq $id } @$entries
        : ();

    if (!$album) {
        $log->error("_handleAlbumDetail could not find album ID " . ($id // 'undef') . " (albums:$dateSlug)");
        return $cb->({ items => [] });
    }

    $log->debug("Opening detail menu for album ID $album->{id} (albums:$dateSlug): $album->{title}");

    my $items = _buildAlbumDetailMenu($album, $client, $args, undef, $dateSlug);
    _appendItemNav($items, $entries, $album->{id}, 'albums', $dateSlug);

    $cb->({
        title => $album->{title},
        items => $items,
    });
}



sub _buildPersonItem {
    my ($person, $isHomeExtra, $dateSlug, $feedType) = @_;
    my $targetDate = $dateSlug || strftime('%m-%d', localtime);
    $feedType    ||= 'people';

    my $displayName = $person->{name} || string('PLUGIN_THISDAY_UNKNOWN');
    $displayName = "$person->{aka} ($displayName)" if $person->{aka};

    my @subParts;
    if ($feedType eq 'recent_deaths') {
        push @subParts, $person->{dead} if $person->{dead};
    } else {
        if (($person->{born_slug} || '') eq $targetDate && $person->{born}) {
            my ($yr) = $person->{born} =~ /(\d{4})/;
            push @subParts, string('PLUGIN_THISDAY_BORN') . ' ' . ($yr || $person->{born});
        }
        if (($person->{dead_slug} || '') eq $targetDate && $person->{dead}) {
            my ($yr) = $person->{dead} =~ /(\d{4})/;
            push @subParts, string('PLUGIN_THISDAY_DIED') . ' ' . ($yr || $person->{dead});
        }
    }

    push @subParts, $person->{band}  if $person->{band};
    push @subParts, $person->{genre} if !$person->{band} && $person->{genre};

    my $sub = join(' - ', @subParts);
    my $img = $person->{picture} || 'html/images/artists.png';

    if ($isHomeExtra) {
        my $proxyIcon = ($img =~ m{^https?://})
            ? '/imageproxy/' . uri_escape_utf8($img) . '/image.jpg'
            : $img;

        return {
            text      => $sub ? "$displayName\n$sub" : $displayName,
            icon      => $proxyIcon,
            type      => 'link',
            addAction => 'go',
            actions   => {
                go => {
                    cmd    => ['thisdayextra', 'items'],
                    params => {
                        menu => "thisdayextra:$feedType:$targetDate:$person->{id}",
                    },
                },
            },
        };
    }

    return {
        name        => $sub ? "$displayName - $sub" : $displayName,
        line1       => $displayName,
        line2       => $sub,
        image       => $img,
        type        => 'link',
        url         => \&_handlePersonDetail,
        passthrough => [{ id => $person->{id}, dateSlug => $targetDate, feedType => $feedType }],
        jive        => {
            actions => {
                go => {
                    cmd    => ['thisdayextra', 'items'],
                    params => {
                        menu => "thisdayextra:$feedType:$targetDate:$person->{id}",
                    },
                },
            },
        },
    };
}


sub _handlePersonDetail {
    my ($client, $cb, $args, $pt) = @_;
    my $id       = ($pt && $pt->{id})       || ($args && $args->{id});
    my $dateSlug = ($pt && $pt->{dateSlug}) || ($args && $args->{dateSlug}) || strftime('%m-%d', localtime);
    my $feedType = ($pt && $pt->{feedType}) || ($args && $args->{feedType}) || 'people';

    my $entries  = _getFilteredEntries($feedType, $dateSlug);
    my ($person) = defined $id
        ? grep { ($_->{id} || '') eq $id } @$entries
        : ();

    if (!$person) {
        $log->error("_handlePersonDetail could not find person for ID: " . ($id // 'undef') . " ($feedType:$dateSlug)");
        return $cb->({ items => [] });
    }

    $log->debug("Opening detail menu for person ID $person->{id} ($feedType:$dateSlug): $person->{name}");

    my $items = _buildPersonDetailMenu($person, $client, $args, undef, $dateSlug, $feedType);
    _appendItemNav($items, $entries, $person->{id}, $feedType, $dateSlug);

    $cb->({
        title => $person->{name},
        items => $items,
    });
}


sub _handleLibraryArtistAlbums {
    my ($client, $cb, $args, $pt) = @_;
    my $contributorId = ($pt && $pt->{contributorId}) || return $cb->({ items => [] });
    my $artistName    = ($pt && $pt->{name}) || '';
    my $isCli         = ($pt && $pt->{isCli}) ? 1 : 0;
    my $matchArtist   = ($pt && $pt->{matchArtist}) || '';

    my @items;
    my %seenAlbum;
    my $contributor = Slim::Schema->find('Contributor', $contributorId);
    if ($contributor) {
        for my $albumObj ($contributor->albums) {
            next if $seenAlbum{ $albumObj->id }++;
            push @items, _buildLibraryAlbumItem($albumObj, $isCli, $matchArtist);
        }
    }

    $cb->({
        title => $artistName,
        items => \@items,
    });
}


sub _handleLibraryAlbumTracks {
    my ($client, $cb, $args, $pt) = @_;
    my $albumId     = ($pt && $pt->{albumId})     || return $cb->({ items => [] });
    my $albumTitle  = ($pt && $pt->{title})       || '';
    my $isCli       = ($pt && $pt->{isCli})       ? 1 : 0;
    my $matchArtist = ($pt && $pt->{matchArtist}) || '';
    my $normMatch   = length($matchArtist) ? Slim::Utils::Text::ignoreCase($matchArtist, 1) : '';

    my @items;
    my $albumObj = Slim::Schema->find('Album', $albumId);
    if ($albumObj) {
        my $albumArtist = $albumObj->contributor ? $albumObj->contributor->name : '';
        my $isComp      = $albumObj->compilation ? 1 : 0;
        my @tracks      = $albumObj->tracks;

        # First pass: check which tracks match $matchArtist
        my @trackMatches;
        my $matchCount = 0;

        if ($normMatch) {
            for my $track (@tracks) {
                my $matched = 0;
                for my $c ($track->artist, $track->contributors) {
                    next unless $c && $c->name;
                    my $normC = Slim::Utils::Text::ignoreCase($c->name, 1);
                    if ($normC eq $normMatch || index($normC, $normMatch) >= 0) {
                        $matched = 1;
                        last;
                    }
                }
                push @trackMatches, $matched;
                $matchCount++ if $matched;
            }
        }

        # Only highlight if some—but not all—tracks match
        my $highlightPartial = ($matchCount > 0 && $matchCount < scalar(@tracks)) ? 1 : 0;
        my $req       = $pt && $pt->{request};
        my $isBrowser = ($pt && $pt->{isWeb}) ? 1 : _isWebBrowser($client, $args, $req);

        $log->debug(sprintf(
            "_handleLibraryAlbumTracks: isBrowser=%d, isCli=%d, isWeb=%s, hasReq=%d, tags='%s', features='%s', clientClass='%s'",
            $isBrowser,
            $isCli,
            ($pt && defined $pt->{isWeb}) ? $pt->{isWeb} : 'undef',
            $req ? 1 : 0,
            ($req && $req->getParam('tags'))     || ($args && $args->{tags})     || '',
            ($req && $req->getParam('features')) || ($args && $args->{features}) || '',
            $client ? ref($client) : 'none'
        ));

        my $matchMarker = $isBrowser ? "\x{2605} " : '* ';

        for my $i (0 .. $#tracks) {
            my $track       = $tracks[$i];
            my $trackArtist = $track->artist ? $track->artist->name : '';
            my $showArtist  = $trackArtist && ($isComp || lc($trackArtist) ne lc($albumArtist));
            my $prefix      = ($highlightPartial && $trackMatches[$i]) ? $matchMarker : '';

            my $displayTitle = $prefix . ($showArtist
                ? $track->title . " - $trackArtist"
                : $track->title);

            my $item = {
                name  => $displayTitle,
                line1 => $prefix . $track->title,
                line2 => $showArtist ? $trackArtist : $albumArtist,
                type  => 'audio',
                url   => $track->url,
            };

            if ($isCli) {
                $item->{jive} = {
                    actions => {
                        go => {
                            cmd    => ['playlistcontrol'],
                            params => {
                                cmd      => 'load',
                                track_id => $track->id,
                            },
                        },
                        play => {
                            cmd    => ['playlistcontrol'],
                            params => {
                                cmd      => 'load',
                                track_id => $track->id,
                            },
                        },
                        add => {
                            cmd    => ['playlistcontrol'],
                            params => {
                                cmd      => 'add',
                                track_id => $track->id,
                            },
                        },
                        'add-hold' => {
                            cmd    => ['playlistcontrol'],
                            params => {
                                cmd      => 'insert',
                                track_id => $track->id,
                            },
                        },
                    },
                };
            }

            push @items, $item;
        }
    }

    $cb->({
        title => $albumTitle,
        items => \@items,
    });
}


sub _buildLibraryAlbumItem {
    my ($albumObj, $isCli, $matchArtist) = @_;

    my $albArtist = $albumObj->contributor ? $albumObj->contributor->name : '';
    my $item = {
        name  => $albArtist ? $albumObj->title . " - $albArtist" : $albumObj->title,
        line1 => $albumObj->title,
        line2 => $albArtist,
        image => $albumObj->artwork ? '/music/' . $albumObj->artwork . '/cover.jpg' : 'html/images/albums.png',
        type  => 'playlist',
    };

    if ($isCli) {
	my %goParams = (
            album_id => $albumObj->id,
            title    => $albumObj->title,
            menu     => 1,
        );
        $goParams{match_artist} = $matchArtist if defined $matchArtist && length $matchArtist;
	
        $item->{jive} = {
            actions => {
                go => {
                    cmd    => ['thisdaysearch', 'items'],
                    params => \%goParams,
                },
                play => {
                    cmd    => ['playlistcontrol'],
                    params => {
                        cmd      => 'load',
                        album_id => $albumObj->id,
                    },
                },
                add => {
                    cmd    => ['playlistcontrol'],
                    params => {
                        cmd      => 'add',
                        album_id => $albumObj->id,
                    },
                },
                'add-hold' => {
                    cmd    => ['playlistcontrol'],
                    params => {
                        cmd      => 'insert',
                        album_id => $albumObj->id,
                    },
                },
            },
        };
    } else {
        my $pt = {
            albumId => $albumObj->id,
            title   => $albumObj->title,
	    isWeb   => 1,
        };
        $pt->{matchArtist} = $matchArtist if defined $matchArtist && length $matchArtist;

        $item->{url}         = \&_handleLibraryAlbumTracks;
        $item->{passthrough} = [$pt];
    }

    return $item;
}


sub _buildAlbumDetailMenu {
    my ($album, $client, $args, $request, $dateSlug) = @_;

    my $artist = $album->{artist} || '';
    $artist .= " ($album->{aka})" if $album->{aka};

    my $img = $album->{picture};
    my @details;

    my $searchArtist = $album->{aka} || $album->{artist} || '';

    # 1. Search Local LMS Library (Album & Artist)
    if ($album->{title}) {
        push @details, _buildSearchMenuItem(
            string('PLUGIN_THISDAY_SEARCH_LIBRARY') . ": $album->{title}",
            $album->{title},
            $img,
            $searchArtist
        );
    }

    if ($searchArtist && lc($searchArtist) ne lc($album->{title} || '')) {
        push @details, _buildSearchMenuItem(
            string('PLUGIN_THISDAY_SEARCH_LIBRARY_ARTIST') . ": $searchArtist",
            $searchArtist,
            $img,
            $searchArtist
        );
    }

    # 2. Streaming Service Links (only shown if a real protocol handler is registered)
    if ($album->{spotify}) {
        my $spotifyUri = ($album->{spotify} =~ m{/album/([a-zA-Z0-9]+)})
            ? "spotify:album:$1"
            : undef;
        _appendServiceLink(\@details, 'spotify', 'Spotify', $album->{spotify}, $spotifyUri);
    }

    if ($album->{youtube}) {
        # my $youtubeUri = ($album->{youtube} =~ m{[?&]list=([a-zA-Z0-9_-]+)})
        #     ? "youtube://playlist/$1"
        #     : undef;
        _appendServiceLink(\@details, 'youtube', 'YouTube', $album->{youtube});
    }

    # 3. Metadata lines
    push @details, { name => string('PLUGIN_THISDAY_ARTIST_PREFIX') . ": $artist", type => 'text' } if $artist;
    push @details, { name => string('PLUGIN_THISDAY_RELEASED') . ": $album->{released}", type => 'text' } if $album->{released};
    push @details, { name => string('PLUGIN_THISDAY_LABEL') . ": $album->{label}", type => 'text' } if $album->{label};
    push @details, { name => string('PLUGIN_THISDAY_PRODUCER') . ": $album->{producer}", type => 'text' } if $album->{producer};

    # 4. Featured Lists & Description
    _appendFeaturedLists(\@details, $album->{_lists}, $client, $args, $request);
    _appendDescription(\@details, $album->{description}, $album, $client, $args, $request, $album->{title}, 'albums', $dateSlug, $album->{id});

    return \@details;
}


sub _buildPersonDetailMenu {
    my ($person, $client, $args, $request, $dateSlug, $feedType) = @_;

    my $searchName = $person->{aka} || $person->{name} || '';
    my $img        = $person->{picture} || 'html/images/artists.png';
    my @details;

    if ($searchName) {
        push @details, _buildSearchMenuItem(
            string('PLUGIN_THISDAY_SEARCH_LIBRARY') . ": $searchName",
	    $searchName,
	    $img,
	    $searchName
        );
    }

    if ($person->{band}) {
        for my $band (split /\s*[,;]\s*/, $person->{band}) {
            next unless length $band;
	    next if lc($band) eq lc($searchName);
	    push @details, _buildSearchMenuItem(
	        string('PLUGIN_THISDAY_SEARCH_LIBRARY_BAND') . ": $band",
	        $band,
	        $img,
	        $band
	    );
	}
    }

    push @details, { name => string('PLUGIN_THISDAY_NAME') . ": $person->{name}", type => 'text' } if $person->{name};
    push @details, { name => string('PLUGIN_THISDAY_AKA') . ": $person->{aka}", type => 'text' } if $person->{aka};
    push @details, { name => string('PLUGIN_THISDAY_BAND') . ": $person->{band}", type => 'text' } if $person->{band};
    push @details, { name => string('PLUGIN_THISDAY_GENRE') . ": $person->{genre}", type => 'text' } if $person->{genre};

    if ($person->{born}) {
        my $bornLine = string('PLUGIN_THISDAY_BORN') . ": $person->{born}";
        $bornLine .= " ($person->{born_place})" if $person->{born_place};
        push @details, { name => $bornLine, type => 'text' };
    }

    if ($person->{dead}) {
        my $deadLine = string('PLUGIN_THISDAY_DIED') . ": $person->{dead}";
        my @deadMeta;
        push @deadMeta, $person->{dead_place} if $person->{dead_place};
        push @deadMeta, string('PLUGIN_THISDAY_AGE') . " $person->{age_at_death}" if $person->{age_at_death};
        $deadLine .= ' (' . join(', ', @deadMeta) . ')' if @deadMeta;
        push @details, { name => $deadLine, type => 'text' };
    }

    if ($person->{dead_cause} && !$prefs->get('hideCauseOfDeath')) {
        push @details, {
            name => string('PLUGIN_THISDAY_CAUSE_OF_DEATH') . ": $person->{dead_cause}",
            type => 'text',
        };
    }

    if ($person->{rock_hall_year}) {
        my $rh = string('PLUGIN_THISDAY_ROCK_HALL') . ": $person->{rock_hall_year}";
        $rh .= " ($person->{rock_hall_as})" if $person->{rock_hall_as};
        push @details, { name => $rh, type => 'text' };
    }

    _appendFeaturedLists(\@details, $person->{_lists}, $client, $args, $request);

    my $sourceList = ($person->{sources} && @{ $person->{sources} })
        ? join(', ', @{ $person->{sources} })
        : $person->{source};

    _appendDescription(\@details, $person->{description}, $person, $client, $args, $request, $person->{name}, $feedType || 'people', $dateSlug, $person->{id});

    return \@details;
}

sub _appendDescription {
    my ($detailsRef, $description, $record, $client, $args, $request, $title, $feedType, $dateSlug, $id) = @_;

    my $isJive     = _isJiveRequest($client, $args, $request);
    my $sourceList = ($record && $record->{sources} && @{ $record->{sources} })
        ? join(', ', @{ $record->{sources} })
        : (($record && $record->{source}) || string('PLUGIN_THISDAY_DEFAULTSOURCE'));
    my $attr       = string('PLUGIN_THISDAY_SOURCE') . ": $sourceList";

    if (!$description) {
        _appendSourceAttribution($detailsRef, $record, $client, $args, $request);
        return;
    }

    if ($isJive) {
        (my $preview = $description) =~ s/\s+/ /g;
        $preview =~ s/^\s+|\s+$//g;
        $preview = substr($preview, 0, 147) . '...' if length($preview) > 150;

        my $item = {
            name        => "$preview ($attr)",
            type        => 'link',
            url         => \&_handleFullDescription,
            passthrough => [{
                title       => $title || string(getDisplayName()),
                description => $description,
                source      => $attr,
            }],
        };

        if ($feedType && defined $id) {
            my $slug = $dateSlug || '';
            $item->{jive} = {
                actions => {
                    go => {
                        cmd    => ['thisdayextra', 'items'],
                        params => {
                            menu => "thisdayextra:desc:$feedType:$slug:$id",
                        },
                    },
                },
            };
        }

        push @$detailsRef, $item;
        return;
    }

    #(my $cleanDesc = $description) =~ s/\R{2,}/\n\n/g;
    (my $cleanDesc = $description) =~ s/\R+/\n\n/g;
    $cleanDesc =~ s/^\s+|\s+$//g;

    push @$detailsRef, {
        name => $cleanDesc,
        type => 'text',
    };

    _appendSourceAttribution($detailsRef, $record, $client, $args, $request);
}


sub _appendFeaturedLists {
    my ($detailsRef, $listsHash, $client, $args, $request) = @_;
    my @lists = sort keys %{ $listsHash || {} };
    return unless @lists;

    my $prefix = string('PLUGIN_THISDAY_FEATURED_ON');

    if (_isWebBrowser($client, $args, $request)) {
        for my $list (@lists) {
            my $url = ref($listsHash->{$list}) ? '' : ($listsHash->{$list} || '');
            _appendExternalLink($detailsRef, "$prefix: $list", $url, $client, $args, $request);
        }
        return;
    }

    for my $list (@lists) {
        push @$detailsRef, {
            name => "$prefix: $list",
            type => 'text',
        };
    }
}


sub _appendExternalLink {
    my ($detailsRef, $label, $url, $client, $args, $request) = @_;
    return unless defined $label && length $label;

    if ($url && _isWebBrowser($client, $args, $request)) {
        push @$detailsRef, {
            name    => $label,
            type    => 'weblink',
            url     => $url,
            weblink => $url,
            jive    => {
                weblink => $url,
            },
        };
    } else {
        push @$detailsRef, {
            name => $label,
            type => 'text',
        };
    }
}


sub _appendSourceAttribution {
    my ($detailsRef, $record, $client, $args, $request) = @_;

    my @sources = ($record && $record->{sources} && @{ $record->{sources} })
        ? @{ $record->{sources} }
        : (($record && $record->{source}) ? ($record->{source}) : (string('PLUGIN_THISDAY_DEFAULTSOURCE')));

    my $srcUrls    = ($record && $record->{source_urls}) || {};
    my $prefix     = string('PLUGIN_THISDAY_SOURCE');
    my $isBrowser  = _isWebBrowser($client, $args, $request);

    # On Jive devices (or when no URLs exist), keep a single compact line
    if (!$isBrowser || !%$srcUrls) {
        push @$detailsRef, {
            name => "($prefix: " . join(', ', @sources) . ")",
            type => 'text',
        };
        return;
    }

    # On web browsers, emit a clickable link per source that has a URL
    for my $src (@sources) {
        my $url = $srcUrls->{$src};
        _appendExternalLink($detailsRef, "$prefix: $src", $url, $client, $args, $request);
    }
}


sub _handleFullDescription {
    my ($client, $cb, $args, $pt) = @_;

    my $title  = ($pt && $pt->{title})       || string(getDisplayName());
    my $desc   = ($pt && $pt->{description}) || '';
    my $source = ($pt && $pt->{source})      || '';

    my $maxLen = 180;
    my @items;

    for my $para (split /\R+/, $desc) {
        $para =~ s/\s+/ /g;
        $para =~ s/^\s+|\s+$//g;
        next unless length $para;

        # Split paragraph into sentences after '.', '!', or '?'
        my @sentences = split /(?<=[.!?])\s+/, $para;
        my $line      = '';

        for my $sent (@sentences) {
            next unless length $sent;

            # If this sentence fits onto the current line, append it
            if (length($line) && (length($line) + 1 + length($sent) <= $maxLen)) {
                $line .= " $sent";
                next;
            }

            # Flush any accumulated line before starting a new sentence
            if (length $line) {
                push @items, { name => $line, type => 'text' };
                $line = '';
            }

            # If the sentence itself is longer than $maxLen (or text has no full stops), wrap on words
            while (length($sent) > $maxLen) {
                my $cut = rindex($sent, ' ', $maxLen);
                $cut = $maxLen if $cut <= 0;
                push @items, {
                    name => substr($sent, 0, $cut),
                    type => 'text',
                };
                $sent = substr($sent, $cut);
                $sent =~ s/^\s+//;
            }

            $line = $sent;
        }

        push @items, { name => $line, type => 'text' } if length $line;
    }

    push @items, { name => "($source)", type => 'text' } if $source;

    $cb->({
        title => $title,
        items => \@items,
    });
}

my %protocolHandlers;

sub _appendServiceLink {
    my ($detailsRef, $protocol, $label, $rawUrl, $uriOverride) = @_;
    return unless $rawUrl;

    if (!exists $protocolHandlers{$protocol}) {
        my $h = Slim::Player::ProtocolHandlers->handlerForProtocol($protocol);
        $protocolHandlers{$protocol} = ($h && $h =~ /::/) ? $h : 0;
        $log->debug("Cached protocol handler for '$protocol': " . ($protocolHandlers{$protocol} || 'none'));
    }

    my $handler = $protocolHandlers{$protocol} || return;
    return if $handler->can('isPlaylistURL') && !$handler->isPlaylistURL($rawUrl);

    my $targetUrl = $uriOverride || $rawUrl;
    $log->debug("Adding $label link ($targetUrl) via handler $handler");

        my %serviceParams = (
        menu     => 1,
        protocol => $protocol,
        label    => $label,
        url      => $targetUrl,
    );

    push @$detailsRef, {
        name        => string('PLUGIN_THISDAY_PLAY_VIA') . " $label",
        type        => 'playlist',
        url         => \&_handleServiceTracks,
        passthrough => [{
            protocol  => $protocol,
            label     => $label,
            targetUrl => $targetUrl,
        }],
        jive => {
            actions => {
                go => {
                    cmd    => ['thisdayservice', 'items'],
                    params => \%serviceParams,
                },
                play => {
                    cmd        => ['thisdayservice', 'playlist', 'play'],
                    params     => \%serviceParams,
                    nextWindow => 'nowPlaying',
                },
                add => {
                    cmd    => ['thisdayservice', 'playlist', 'add'],
                    params => \%serviceParams,
                },
                'add-hold' => {
                    cmd    => ['thisdayservice', 'playlist', 'insert'],
                    params => \%serviceParams,
                },
                more => {
                    cmd    => ['thisdayservice', 'items'],
                    params => {
                        %serviceParams,
                        isContextMenu => 1,
                    },
                    window => { isContextMenu => 1 },
                },
            },
        },
    };
}


sub _insertDayNavItems {
    my ($itemsRef, $feedType, $dateSlug, $dateLabel) = @_;

    if (!$dateLabel) {
        my ($mon, $day) = split(/-/, $dateSlug || '');
        my $monthInfo = $MONTHS[($mon || 1) - 1];
        $dateLabel = string($monthInfo->{tokenshort}) . ' ' . int($day || 1);
    }

    my ($prevSlug, $prevLabel) = _stepDate($dateSlug, -1);
    my ($nextSlug, $nextLabel) = _stepDate($dateSlug,  1);

    my $shortType = $feedType eq 'people'
        ? string('PLUGIN_THISDAY_PEOPLE_SHORT')
        : string('PLUGIN_THISDAY_ALBUMS_SHORT');

    my $otherFeed      = $feedType eq 'people' ? 'albums' : 'people';
    my $otherShortType = $otherFeed eq 'people'
        ? string('PLUGIN_THISDAY_PEOPLE_SHORT')
        : string('PLUGIN_THISDAY_ALBUMS_SHORT');
    my $otherImg       = $otherFeed eq 'people' ? 'html/images/artists.png' : 'html/images/albums.png';

    my $filterLabel = $prefs->get('libraryOnly')
        ? string('PLUGIN_THISDAY_FILTER_ON')
        : string('PLUGIN_THISDAY_FILTER_OFF');

    unshift @$itemsRef,
        _buildFeedNavItem(string('PLUGIN_THISDAY_PREV_DAY') . " ($prevLabel)", 'html/images/years.png', $feedType, $prevSlug, $prevLabel),
        _buildFeedNavItem(string('PLUGIN_THISDAY_NEXT_DAY') . " ($nextLabel)", 'html/images/years.png', $feedType, $nextSlug, $nextLabel),
        {
            name        => $filterLabel,
            title       => "$shortType ($dateLabel)",
            image       => 'html/images/plugin.png',
            type        => 'link',
            url         => \&_handleToggleLibraryFilter,
            passthrough => [{ feedType => $feedType, dateSlug => $dateSlug, dateLabel => $dateLabel }],
            jive        => {
                actions => {
                    go => {
                        cmd    => ['thisdaytoggle', 'items'],
                        params => {
                            menu      => 1,
                            feedType  => $feedType,
                            dateSlug  => $dateSlug,
                            dateLabel => $dateLabel,
                        },
                    },
                },
            },
        },
        _buildFeedNavItem("$otherShortType ($dateLabel)", $otherImg, $otherFeed, $dateSlug, $dateLabel),
        {
            name  => string('PLUGIN_THISDAY_BACK_TO_TOP'),
            title => string(getDisplayName()),
            image => 'html/images/years.png',
            type  => 'link',
            url   => \&handleRootFeed,
            jive  => {
                actions => {
                    go => {
                        cmd    => ['thisday', 'items'],
                        params => { menu => 1 },
                    },
                },
            },
        },
        {
            name        => "$shortType ($dateLabel)",
            image       => ($feedType eq 'people' ? 'html/images/artists.png' : 'html/images/albums.png'),
            type        => 'header-basic',
            url         => \&handleFeed,
            passthrough => [{ feedType => $feedType, dateSlug => $dateSlug, dateLabel => $dateLabel }],
            jive        => {
                params => {
                    menu      => 1,
                    feedType  => $feedType,
                    dateSlug  => $dateSlug,
                    dateLabel => $dateLabel,
                },
            },
        };


}


sub _getFilteredEntries {
    my ($feedType, $dateSlug) = @_;
    my $cacheKey = _cacheKeyFor($feedType, $dateSlug);
    my $cached   = _getCache($cacheKey) || [];
    return [] unless @$cached;

    my %checked;
    my $daysFiltered = _applyRecentDaysFilter($feedType, $cached);
    my $enriched     = _enrichWithLocalImages($feedType, $daysFiltered, \%checked);
    return _applyLibraryFilter($feedType, $enriched, \%checked);
}


sub _appendItemNav {
    my ($detailsRef, $entries, $currentId, $feedType, $dateSlug) = @_;

    my @navItems;

    if ($entries && scalar(@$entries) > 1) {
        my $idx;
        for my $i (0 .. $#$entries) {
            if (($entries->[$i]->{id} || '') eq ($currentId || '')) {
                $idx = $i;
                last;
            }
        }

        if (defined $idx) {
            my $total    = scalar @$entries;
            my $prevItem = $entries->[ ($idx - 1) % $total ];
            my $nextItem = $entries->[ ($idx + 1) % $total ];
            my $handler  = ($feedType eq 'people' || $feedType eq 'recent_deaths')
                ? \&_handlePersonDetail
                : \&_handleAlbumDetail;

            my $makeNav = sub {
                my ($prefix, $target) = @_;
                my $label = $target->{title} || $target->{name} || '';
                my $img   = $target->{picture}
                    || (($feedType eq 'people' || $feedType eq 'recent_deaths') ? 'html/images/artists.png' : 'html/images/albums.png');

                return {
                    name        => "$prefix: $label",
                    image       => $img,
                    type        => 'link',
                    url         => $handler,
                    passthrough => [{ id => $target->{id}, dateSlug => $dateSlug, feedType => $feedType }],
                    jive        => {
                        actions => {
                            go => {
                                cmd    => ['thisdayextra', 'items'],
                                params => {
                                    menu => "thisdayextra:$feedType:$dateSlug:$target->{id}",
                                },
                            },
                        },
                    },
                };
            };

            push @navItems,
                $makeNav->(string('PLUGIN_THISDAY_PREV_ITEM'), $prevItem),
                $makeNav->(string('PLUGIN_THISDAY_NEXT_ITEM'), $nextItem);
        }
    }

    push @navItems, {
        name  => string('PLUGIN_THISDAY_BACK_TO_TOP'),
        title => string(getDisplayName()),
        image => 'html/images/years.png',
        type  => 'link',
        url   => \&handleRootFeed,
        jive  => {
            actions => {
                go => {
                    cmd    => ['thisday', 'items'],
                    params => { menu => 1 },
                },
            },
        },
    };

    unshift @$detailsRef, @navItems;
}


sub _labelForUrl {
    my $url = shift;
    return '' unless defined $url && $url =~ m{^https?://([^/?#:]+)}i;

    my $host = lc($1);
    $host =~ s/^www\.//;

    return 'Wikipedia'   if $host =~ /(?:^|\.)wikipedia\.org$/;
    return 'Discogs'     if $host =~ /(?:^|\.)discogs\.com$/;
    return 'MusicBrainz' if $host =~ /(?:^|\.)musicbrainz\.org$/;
    return 'AllMusic'    if $host =~ /(?:^|\.)allmusic\.com$/;
    return 'Last.fm'     if $host =~ /(?:^|\.)last\.fm$/;

    return $host;
}


sub _addRecordSource {
    my ($record, $label, $url) = @_;
    return unless $record && defined $label && length $label;

    unless (grep { $_ eq $label } @{ $record->{sources} || [] }) {
        push @{ $record->{sources} }, $label;
    }

    if ($url && $url =~ m{^https?://}i) {
        $record->{source_urls}->{$label} ||= $url;
    }
}


sub _handleSelectMonth {
    my ($client, $cb) = @_;

    my @items = map {
        my $m = $_;
        {
            name        => string($m->{token}),
            type        => 'link',
            url         => \&_handleSelectDay,
            passthrough => [{ month => $m }],
        };
    } @MONTHS;

    $cb->({
        title => string('PLUGIN_THISDAY_SELECT_DATE'),
        items => \@items,
    });
}

sub _handleSelectDay {
    my ($client, $cb, $args, $pt) = @_;

    my $m         = ($pt && $pt->{month}) || $MONTHS[0];
    my $monthName = string($m->{token});
    my @items;

    for my $d (1 .. $m->{days}) {
        my $dayStr   = sprintf('%02d', $d);
        my $dateSlug = "$m->{num}-$dayStr";
        my $label    = "$monthName $d";

        push @items, {
            name        => $label,
            type        => 'link',
            url         => \&_handleDateCategories,
            passthrough => [{ dateSlug => $dateSlug, dateLabel => $label }],
        };
    }

    $cb->({
        title => $monthName,
        items => \@items,
    });
}


sub _handleDateCategories {
    my ($client, $cb, $args, $pt) = @_;

    my $dateSlug  = ($pt && $pt->{dateSlug})  || strftime('%m-%d', localtime);
    my $dateLabel = ($pt && $pt->{dateLabel}) || $dateSlug;

    $cb->({
        title => $dateLabel,
        items => [
            _buildFeedNavItem(string('PLUGIN_THISDAY_ALBUMS_SHORT') . " ($dateLabel)", 'html/images/albums.png', 'albums', $dateSlug, $dateLabel),
            _buildFeedNavItem(string('PLUGIN_THISDAY_PEOPLE_SHORT') . " ($dateLabel)", 'html/images/artists.png', 'people', $dateSlug, $dateLabel),
        ],
    });
}


sub cliRequest {
    my $request = shift;

    Slim::Control::XMLBrowser::cliQuery('thisdayextra', sub {
        my ($client, $cb, $args) = @_;

        my $menu  = $request->getParam('menu') || '';
        my @parts = split(/:/, $menu);

        # Handle Jive full-description sub-menu: thisdayextra:desc:<feedType>:<dateSlug>:<id>
        if (($parts[1] || '') eq 'desc') {
            my (undef, undef, $subFeed, $dateSlug, $id) = split(/:/, $menu, 5);
            if ($subFeed && defined $id) {
                my $cacheKey = _cacheKeyFor($subFeed, $dateSlug);
                my ($entry)  = grep { ($_->{id} || '') eq $id } @{ _getCache($cacheKey) || [] };
                if ($entry) {
                    my $sourceList = ($entry->{sources} && @{ $entry->{sources} })
                        ? join(', ', @{ $entry->{sources} })
                        : $entry->{source};
                    my $provider = $sourceList || string('PLUGIN_THISDAY_DEFAULTSOURCE');
                    my $attr     = string('PLUGIN_THISDAY_SOURCE') . ": $provider";

                    return _handleFullDescription($client, $cb, $args, {
                        title       => $entry->{title} || $entry->{name} || string(getDisplayName()),
                        description => $entry->{description} || '',
                        source      => $attr,
                    });
                }
            }
            return $cb->({ items => [] });
        }

        my (undef, $feedType, $dateSlug, $id) = split(/:/, $menu, 4);

        if ($feedType && $dateSlug && defined $id) {
            my $entries = _getFilteredEntries($feedType, $dateSlug);
            my ($entry) = grep { ($_->{id} || '') eq $id } @$entries;

            if ($entry) {
                my $items = ($feedType eq 'people' || $feedType eq 'recent_deaths')
                    ? _buildPersonDetailMenu($entry, $client, $args, $request, $dateSlug, $feedType)
                    : _buildAlbumDetailMenu($entry, $client, $args, $request, $dateSlug);

                _appendItemNav($items, $entries, $entry->{id}, $feedType, $dateSlug);

                my @cleanItems = map {
                    if (($_->{type} || '') eq 'search') {
                        ();
		    } elsif ($_->{passthrough} && $_->{passthrough}[0]{query}) {
                        my $q  = $_->{passthrough}[0]{query};
                        my $ma = $_->{passthrough}[0]{matchArtist};
                        my %sParams = (
                            menu  => 1,
                            query => $q,
                        );
                        $sParams{match_artist} = $ma if defined $ma && length $ma;

                        +{
                            name  => $_->{name},
                            image => $_->{image},
                            type  => 'link',
                            jive  => {
                                actions => {
                                    go => {
                                        cmd    => ['thisdaysearch', 'items'],
                                        params => \%sParams,
                                    },
                                },
                            },
                        };
                    } else {
                        $_;
                    }
                } @$items;

                return $cb->({
                    title => $entry->{title} || $entry->{name} || '',
                    items => \@cleanItems,
                });
            }
        }

        $cb->({ items => [] });
    }, $request);
}


sub cliSearchRequest {
    my $request = shift;

    Slim::Control::XMLBrowser::cliQuery('thisdaysearch', sub {
        my ($client, $cb, $args) = @_;

        my $artistId    = $request->getParam('artist_id');
        my $albumId     = $request->getParam('album_id');
        my $title       = $request->getParam('title')        || '';
        my $matchArtist = $request->getParam('match_artist') || '';

        if (defined $artistId) {
            return _handleLibraryArtistAlbums($client, $cb, $args, {
                contributorId => $artistId,
                name          => $title,
                matchArtist   => $matchArtist,
                isCli         => 1,
                request       => $request,
            });
        }

        if (defined $albumId) {
            return _handleLibraryAlbumTracks($client, $cb, $args, {
                albumId     => $albumId,
                title       => $title,
                matchArtist => $matchArtist,
                isCli       => 1,
                request     => $request,
            });
        }

        my $query = $request->getParam('query');
        my $pt    = { isCli => 1 };
        $pt->{query}       = $query       if defined $query;
        $pt->{matchArtist} = $matchArtist if length $matchArtist;

        _handleLibrarySearch($client, $cb, $args, $pt);
    }, $request);
}


sub _handleLibrarySearch {
    my ($client, $cb, $args, $pt) = @_;

    my $isCli = ($pt && $pt->{isCli}) ? 1 : 0;
    my $query = ($pt && defined $pt->{query})
        ? $pt->{query}
        : ($args && defined $args->{search} ? $args->{search} : '');
    $query =~ s/^\s+|\s+$//g;
    my $matchArtist = ($pt && $pt->{matchArtist}) || '';

    $log->debug("Library search executed for query='$query' (isCli=$isCli)");

    my @results;

    if (!$isCli) {
        push @results, {
            name => string('PLUGIN_THISDAY_CUSTOM_SEARCH'),
            type => 'search',
            url  => \&_handleLibrarySearch,
        };
    }

    my $normQuery = Slim::Utils::Text::ignoreCase($query, 1);

    if (defined $normQuery && length $normQuery) {
        # 1. Matching Artists / Bands (deduplicated across multiple roles)
        my $contributors = Slim::Schema->search('Contributor', {
            namesearch => { like => "%$normQuery%" },
        });

        my %seenContributor;
        while (my $contributor = $contributors->next) {
            next if $seenContributor{ $contributor->id }++;

            my $item = {
                name  => string('PLUGIN_THISDAY_ARTIST_PREFIX') . ': ' . $contributor->name,
                image => 'html/images/artists.png',
                type  => 'link',
            };

            if ($isCli) {
		my %params = (
		    artist_id => $contributor->id,
		    title     => $contributor->name,
		    menu      => 1,
		);
		$params{match_artist} = $matchArtist if length $matchArtist;
		$item->{jive} = {
		    actions => {
		        go => {
			    cmd    => ['thisdaysearch', 'items'],
			    params => \%params,
			},
		    },
		};
	    } else {
	        $item->{url}         = \&_handleLibraryArtistAlbums;
		$item->{passthrough} = [{
		    contributorId => $contributor->id,
		    name          => $contributor->name,
		    matchArtist   => $matchArtist,
		}];
	    }

            push @results, $item;
        }

        # 2. Matching Albums
        my $albums = Slim::Schema->search('Album', {
            titlesearch => { like => "%$normQuery%" },
        });

        while (my $albumObj = $albums->next) {
            my $item = _buildLibraryAlbumItem($albumObj, $isCli, $matchArtist);
            $item->{name} = string('PLUGIN_THISDAY_ALBUM_PREFIX') . ': ' . $item->{name};
            push @results, $item;
        }
    }

    my $hasMatches = grep { ($_->{type} || '') =~ /^(?:link|playlist)$/ } @results;
    if (!$hasMatches) {
        push @results, {
            name => string('PLUGIN_THISDAY_NO_MATCHES') . ": '$query'",
            type => 'text',
        };
    }

    $cb->({
        title => string('PLUGIN_THISDAY_LIBRARY_TITLE') . ": $query",
        items => \@results,
    });
}


sub _scheduleMidnightRefresh {
    Slim::Utils::Timers::killTimers(undef, \&_onMidnightRefresh);

    my $now    = time();
    my $offset = 5 + int(rand(55)); # Random integer from 5 to 59

    # Advance 25 hours from start of today to land safely in tomorrow across DST changes
    my (undef, undef, undef, $mday, $mon, $year) = localtime($now);
    my (undef, undef, undef, $nMday, $nMon, $nYear) = localtime(timelocal(0, 0, 0, $mday, $mon, $year) + 90000);

    my $nextMidnight = timelocal($offset, 0, 0, $nMday, $nMon, $nYear);
    my $delay        = int($nextMidnight - $now);

    $log->debug("Scheduling next midnight Home Extra refresh at 00:00:" . sprintf('%02d', $offset) . " (in ${delay}s)");
    Slim::Utils::Timers::setTimer(undef, $nextMidnight, \&_onMidnightRefresh);
}


sub _onMidnightRefresh {
    $log->info("Midnight rollover triggered; refreshing Home Extras");

    # Optional: clear yesterday's cache (or call __PACKAGE__->clearCache())
    # Note: signalHomeExtraUpdate() notifies all open Material Skin clients to re-query
    __PACKAGE__->clearCache();
    _scheduleMidnightRefresh();
}


sub _stepDate {
    my ($dateSlug, $deltaDays) = @_;

    my ($mon, $day) = split(/-/, $dateSlug || '');
    $mon = ($mon || 1) - 1;
    $day ||= 1;

    # Use leap year 2000 at noon (12:00) so Feb 29 is preserved and DST never shifts the day
    my $baseTs = timelocal(0, 0, 12, $day, $mon, 2000);
    my (undef, undef, undef, $nDay, $nMon) = localtime($baseTs + ($deltaDays * 86400));

    my $newSlug   = sprintf('%02d-%02d', $nMon + 1, $nDay);
    my $monthInfo = $MONTHS[$nMon];
    my $newLabel  = string($monthInfo->{tokenshort}) . " $nDay";

    return ($newSlug, $newLabel);
}

sub _expandSourceTemplate {
    my ($template, $targetDate) = @_;
    return '' unless defined $template && length $template;

    my ($monStr, $dayStr) = split(/-/, $targetDate, 2);
    my $monInt = int($monStr || 1);
    my $dayInt = int($dayStr || 1);

    my $out = $template;
    $out = singlekeywordreplace($out, 'date',         $targetDate);
    $out = singlekeywordreplace($out, 'month_padded', sprintf('%02d', $monInt));
    $out = singlekeywordreplace($out, 'day_padded',   sprintf('%02d', $dayInt));
    $out = singlekeywordreplace($out, 'month',        $monInt);
    $out = singlekeywordreplace($out, 'day',          $dayInt);
    $out = keywordreplace('', '', '', 0, $out);

    return $out;
}

sub _mergeEntries {
    my ($feedType, $resultsByIdx, $targetDate) = @_;

    my @merged;
    my %byNormKey;
    my $isPersonFeed = ($feedType eq 'people' || $feedType eq 'recent_deaths') ? 1 : 0;

    my $indexEntry = sub {
        my $entry = shift;
        my @keys = $isPersonFeed
            ? ($entry->{name}, $entry->{aka})
            : ($entry->{title});

        for my $candidate (@keys) {
            next unless defined $candidate && length $candidate;
            my $norm = Slim::Utils::Text::ignoreCase($candidate, 1);
            push @{ $byNormKey{$norm} }, $entry if defined $norm && length $norm;
        }
    };

    for my $srcList (@$resultsByIdx) {
        next unless $srcList && @$srcList;

        for my $item (@$srcList) {
            if ($targetDate) {
                if ($feedType eq 'people') {
                    my $bornMatch = ($item->{born_slug} || '') eq $targetDate;
                    my $deadMatch = ($item->{dead_slug} || '') eq $targetDate;
                    next if ($item->{born_slug} || $item->{dead_slug}) && !$bornMatch && !$deadMatch;
                } elsif ($feedType eq 'albums' && ($item->{release_date} || '') =~ /^\d{4}-(\d{2}-\d{2})/) {
                    next unless $1 eq $targetDate;
                }
            }

            my @candidates = $isPersonFeed
                ? ($item->{name}, $item->{aka})
                : ($item->{title});

            my $target;
            for my $cand (@candidates) {
                next unless defined $cand && length $cand;
                my $norm    = Slim::Utils::Text::ignoreCase($cand, 1);
                my $matches = ($norm && $byNormKey{$norm}) ? $byNormKey{$norm} : [];

                if ($isPersonFeed) {
                    ($target) = grep {
                        my $mYear = ($_->{dead} || '') =~ /(\d{4})/ ? $1 : '';
                        my $sYear = ($item->{dead} || '') =~ /(\d{4})/ ? $1 : '';
                        !$mYear || !$sYear || $mYear eq $sYear;
                    } @$matches;
                } else {
                    ($target) = grep {
                        lc($_->{artist} || '') eq lc($item->{artist} || '')
                    } @$matches;
                }
                last if $target;
            }

            if ($target) {
                $isPersonFeed
                    ? _augmentPersonRecord($target, $item)
                    : _augmentAlbumRecord($target, $item);
            } else {
                push @merged, $item;
                $indexEntry->($item);
            }
        }
    }

    return \@merged;
}


sub _isJiveRequest {
    my ($client, $args, $request) = @_;

    return 0 if $args && $args->{isWeb};

    my $tags     = ($args && $args->{tags})     || ($request && $request->getParam('tags'))     || '';
    my $features = ($args && $args->{features}) || ($request && $request->getParam('features')) || '';

    # Material Skin sends features=hi (and no 'jive' tag) -> render full multi-line web layout
    return 0 if $features =~ /\bhi\b/i && $tags !~ /\bjive\b/i;

    # SqueezePlay / Jive UI sets isJive or passes 'jive' in tags (or lacks web/hi markers on a CLI menu query)
    return 1 if ($args && $args->{isJive}) || $tags =~ /\bjive\b/i;

    # Fallback: if a CLI menu request came in without Material Skin's features=hi, treat as Jive/hardware UI
    return 1 if $request && !$features;

    return ($client && $client->isa('Slim::Player::SqueezePlay')) ? 1 : 0;
}


sub _ymdToDayNum {
    my ($y, $m, $d) = @_;
    return undef unless defined $y && defined $m && defined $d;

    # Shift Jan/Feb to months 13/14 of the previous year so leap day is at year-end
    if ($m <= 2) {
        $y -= 1;
        $m += 12;
    }

    return 365 * $y
         + int($y / 4)
         - int($y / 100)
         + int($y / 400)
         + int((153 * ($m - 3) + 2) / 5)
         + $d;
}


sub _isWebBrowser {
    my ($client, $args, $request) = @_;
    return _isJiveRequest($client, $args, $request) ? 0 : 1;
}


sub _getCache {
    my $key = shift;
    return $cache->get($key);
}

sub _setCache {
    my ($key, $entries) = @_;

    my $ttl = ($key eq 'recent_deaths') ? $RECENT_DEATHS_CACHE_TTL : $CACHE_TTL;
    $cache->set($key, $entries, $ttl);

    my $keys = $cache->get('_keys') || {};
    $keys->{$key} = 1;
    $cache->set('_keys', $keys, $CACHE_TTL);
}

sub clearCache {
    my $class = shift;

    $log->info("Clearing ThisDay disk cache");

    my $keys = $cache->get('_keys') || {};
    for my $key (keys %$keys) {
        $cache->remove($key);
    }
    $cache->remove('_keys');

    if ( Slim::Utils::PluginManager->isEnabled('Plugins::MaterialSkin::Plugin')
      && Plugins::MaterialSkin::Plugin->can('signalHomeExtraUpdate') ) {
        Plugins::MaterialSkin::Plugin->signalHomeExtraUpdate();
    }
}

sub _cacheKeyFor {
    my ($feedType, $dateSlug) = @_;
    return 'recent_deaths' if $feedType eq 'recent_deaths';

    my $targetDate = $dateSlug || strftime('%m-%d', localtime);
    return "$feedType:$targetDate";
}


# Borrowed from RadioNowPlaying and simplified
# replace keywords in given string with calculated text - returns result
# note: if the given string has similar keywords that form part of a set then results are unpredictable
# for example ... ${remotedate2a} and ${remotedate2b}
# caller could split and then loop or rewrite this routine
sub keywordreplace {
	my ( $station, $provider, $url, $unixtime, $source, $opt_blank, $opt_urlencode ) = @_;
	
	$opt_blank = V_NOBLANKIFUNMATCHED if !defined  $opt_blank;
	$opt_urlencode = V_NOURLENCODE if !defined $opt_urlencode;
	
	my $tracelevel = 0;
	
	if ( $source =~ /\$\{.*\}/ ){
		# Special string to be replaced
		#$dumped = Data::Dump::dump($stationSet->{$station});
		#main::DEBUGLOG && $log->is_debug && $log->debug("$station - stationSet $dumped");
		#main::DEBUGLOG && $log->is_debug && $log->debug("$station - keywordreplace given $source");
		
		$source = singlekeywordreplace( $source, 'pluginversion', $VERSION, $opt_urlencode);
		$source = singlekeywordreplace( $source, 'productid', $productid, $opt_urlencode);
		$source = singlekeywordreplace( $source, 'pluginname', $pluginName, $opt_urlencode);
		$source = singlekeywordreplace( $source, 'packagename', $pluginNamePackage, $opt_urlencode);
		$source = singlekeywordreplace( $source, 'package', __PACKAGE__, $opt_urlencode);
		$source = singlekeywordreplace( $source, 'serverid', $g_serverid, $opt_urlencode);
		
		main::DEBUGLOG && $log->is_debug && $log->debug("$station - keywordreplace result $source") if $tracelevel > 3;
	}

	if ( $source =~ /\$\{.*\}/ && $opt_blank == V_BLANKIFUNMATCHED ){
		main::DEBUGLOG && $log->is_debug && $log->debug("$station - keywordreplace wiping source as something unreplaced $source");
		$source = '';
	}
	
	return $source;	
}



# singlekeywordreplace( $source, $keyword, $value, $encodeflag )
# $source - string to have keyword replaced
# $keyword - regex match string for keyword to be replaced (automatically adds ${...}) - if ends with _enc then always urlencode
# $value - string to replace the keyword with
# $encodeflag - whether or not the replacement value should be urlencoded
# 
# returns modified string
sub singlekeywordreplace {
	my ( $source, $keyword, $value, $encodeflag ) = @_;

	$encodeflag = V_NOURLENCODE if !defined $encodeflag;

	my $s = $value;
	
	if ( $source =~ /\$\{$keyword\}/ ){
		$s = uri_escape_utf8($s) if $encodeflag == V_URLENCODE;
		$source =~ s/\$\{$keyword\}/$s/g;
	}

	my $keywordenc = $keyword.'_enc';
	if ( $source =~ /\$\{$keywordenc\}/ ){
		# special case - keyword ends with _enc so force encoding
		$encodeflag = V_URLENCODE;
		$keyword = $keywordenc;
		$s = uri_escape_utf8($s) if $encodeflag == V_URLENCODE;
		$source =~ s/\$\{$keyword\}/$s/g;
	}
	
	return $source;
}

sub _pluginDataFor {
	my $class = shift;
	my $key   = shift;

	my $pluginData = Slim::Utils::PluginManager->dataForPlugin($class);

	if ($pluginData && ref($pluginData) && $pluginData->{$key}) {
		return $pluginData->{$key};
	}

	return undef;
}

# from
# https://upload.wikimedia.org/wikipedia/en/e/e3/TimeOutDaveBrubeckQuartet.jpg?utm_source=en.wikipedia.org&utm_campaign=imageinfo&utm_content=original
# to
# https://upload.wikimedia.org/wikipedia/en/thumb/e/e3/TimeOutDaveBrubeckQuartet.jpg/500px-TimeOutDaveBrubeckQuartet.jpg
sub _fixWikimediaUrl {
    my $url = shift;
    return $url unless $url;

    (my $cleanUrl = $url) =~ s/\?.*$//;

    if ($cleanUrl =~ m{^(https?://upload\.wikimedia\.org/wikipedia/[^/]+)/(?!thumb/)([^/]+/[^/]+/([^/]+))$}) {
        my ($prefix, $rest, $filename) = ($1, $2, $3);
        my $thumb = "$prefix/thumb/$rest/500px-$filename";
        $thumb .= '.png' if $filename =~ /\.svg$/i;
        return $thumb;
    }

    return $url;
}

1;
