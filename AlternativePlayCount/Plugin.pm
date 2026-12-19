#
# Alternative Play Count
# (c) 2022 AF
# Licensed under the GPLv3 - see LICENSE file
#

package Plugins::AlternativePlayCount::Plugin;

use strict;
use warnings;
use utf8;

use base qw(Slim::Plugin::Base);

use Slim::Utils::Log;
use Slim::Utils::Strings qw(string cstring);
use Slim::Utils::Prefs;
use Slim::Utils::Text;
use Slim::Schema;
use Slim::Utils::DateTime;
use Digest::MD5 qw(md5_hex);
use File::Spec::Functions qw(:ALL);
use File::stat;
use List::Util qw(max);
use POSIX qw(strftime mktime floor ceil);
use Scalar::Util qw(blessed);
use XML::Parser;
use HTML::Entities;
use Unicode::Normalize;

use Plugins::AlternativePlayCount::Common ':all';
use Plugins::AlternativePlayCount::Importer;

my $log = Slim::Utils::Log->addLogCategory({
	'category' => 'plugin.alternativeplaycount',
	'defaultLevel' => 'ERROR',
	'description' => 'PLUGIN_ALTERNATIVEPLAYCOUNT',
});
my $serverPrefs = preferences('server');
my $prefs = preferences('plugin.alternativeplaycount');

my (%restoreitem, $currentKey, $inTrack, $inValue, $backupFH, $backupParser, $backupParserNB, $restorestarted);
my ($restoreTotalCount, $restoreCombinedItemsDone, $restoreCombinedTotal, $restoreDone, $opened);
my ($restoreCount, $restoreErrors, $unidentifiableCount, $unmatchedCount, $backupSourceOS, $backupSourceCodepage, $preferCodepageFirst) = (0, 0, 0, 0, undef, undef, 0);
my @unmatchedTrackURLs;

my (%extRestoreItem, $extCurrentKey, $extInEntry, $extInPlayer, $extInValue, $extRestoreFH, $extRestoreParser, $extRestoreParserNB, $extRestoreTotalCount, $extPlayHistoryTotalCount, $extRestoreDone);
my $jiveHomeMenuActive = 0;
my ($extOpened, $extPlayHistoryRestoredCount, $extPlayerRestoredCount, $extRestoreErrors, $extSkippedCount, $extBackupSourceOS, $extPlayerTotalCount) = (0, 0, 0, 0, 0, undef, 0);

my $ratingslight_enabled;
my %itemNames;
my %nonTrackContentTypes = map {$_ => 1} qw(ssp cpl src dir); # content types of non-playable rows in the tracks table
my %resetObjectTypes = map {$_ => 1} qw(track album artist genre playlist year decade);
my %resetInfoItems = map {$_ => 1} qw(playCount skipCount dynPSval all);
my %resetInfoItemsLC = map {lc($_) => $_} keys %resetInfoItems;

sub initPlugin {
	my $class = shift;
	$class->SUPER::initPlugin(@_);

	initPrefs();

	if (main::WEBUI) {
		require Plugins::AlternativePlayCount::Settings::Basic;
		require Plugins::AlternativePlayCount::Settings::BackupRestore;
		require Plugins::AlternativePlayCount::Settings::Reset;
		require Plugins::AlternativePlayCount::Settings::Autorating;
		require Plugins::AlternativePlayCount::Settings::PlayHistory;
		Plugins::AlternativePlayCount::Settings::Basic->new($class);
		Plugins::AlternativePlayCount::Settings::BackupRestore->new($class);
		Plugins::AlternativePlayCount::Settings::Reset->new($class);
		Plugins::AlternativePlayCount::Settings::Autorating->new($class);
		Plugins::AlternativePlayCount::Settings::PlayHistory->new($class);

		Slim::Web::Pages->addPageFunction('resetvalues', \&resetValuesWeb);
		Slim::Web::Pages->addPageFunction('playhistory', \&playHistoryWeb);
	}

	Slim::Menu::TrackInfo->registerInfoProvider(zzzz_apcplaycount => (
		isa => 'bottom',
		func => sub { return trackInfoHandler('track', 'playCount', @_); }
	));
	Slim::Menu::TrackInfo->registerInfoProvider(zzzz_apclastplayed => (
		after => 'zzzz_apcplaycount',
		func => sub { return trackInfoHandler('track', 'lastPlayed', @_); }
	));
	Slim::Menu::TrackInfo->registerInfoProvider(zzzz_apcskipcount => (
		after => 'zzzz_apcplaycount',
		func => sub { return trackInfoHandler('track', 'skipCount', @_); }
	));
	Slim::Menu::TrackInfo->registerInfoProvider(zzzz_apclastskipped => (
		after => 'zzzz_apcskipcount',
		func => sub { return trackInfoHandler('track', 'lastSkipped', @_); }
	));
	Slim::Menu::TrackInfo->registerInfoProvider(zzzz_apcdynpsval => (
		after => 'zzzz_apclastskipped',
		func => sub { return trackInfoHandler('track', 'dynPSval', @_); }
	));
	Slim::Menu::TrackInfo->registerInfoProvider(zzzz_apcresettrackvals => (
		after => 'zzzz_apcdynpsval',
		func => sub { return trackInfoHandler('track', 'all', @_); }
	));

	registerBatchResetContextMenus();

	Slim::Music::Import->addImporter('Plugins::AlternativePlayCount::Importer', {
		'type' => 'post',
		'weight' => 299,
		'use' => 1,
	});

	addTitleFormat('APC_PLAYCOUNT');
	addTitleFormat('APC_SKIPCOUNT');
	addTitleFormat('APC_DPSV');
	Slim::Music::TitleFormatter::addFormat('APC_PLAYCOUNT',
		sub { my $track = shift; return getTitleFormat($track, 'playCount'); }, 1);
	Slim::Music::TitleFormatter::addFormat('APC_SKIPCOUNT',
		sub { my $track = shift; return getTitleFormat($track, 'skipCount'); }, 1);
	Slim::Music::TitleFormatter::addFormat('APC_DPSV',
		sub { my $track = shift; return getTitleFormat($track, 'dynPSval'); }, 1);

	Slim::Control::Request::addDispatch(['alternativeplaycount','resetvalueschoice'], [0, 1, 1, \&resetValuesChoiceJive]);
	Slim::Control::Request::addDispatch(['alternativeplaycount','resetvalues'], [0, 1, 1, \&resetValuesJive]);
	Slim::Control::Request::addDispatch(['alternativeplaycount','trackvalues'], [0, 1, 1, \&_trackValuesQuery]);
	Slim::Control::Request::addDispatch(['alternativeplaycount','skipwithoutcount','_trackid'], [1, 1, 1, \&_skipWithoutCount]);
	Slim::Control::Request::addDispatch(['alternativeplaycount', 'jiveplayhistoryclientsel', '_type', '_objectid', '_objectname', '_urlmd5'], [1, 0, 1, \&_jivePlayHistoryClientSel]);
	Slim::Control::Request::addDispatch(['alternativeplaycount', 'jiveplayhistoryitems', '_type', '_objectid', '_clientid'], [1, 0, 1, \&_jivePlayHistoryItems]);
	Slim::Control::Request::addDispatch(['alternativeplaycount', 'jiveplayhistorydates', '_clientid'], [1, 0, 1, \&_jivePlayHistoryDates]);
	Slim::Control::Request::addDispatch(['alternativeplaycount', 'jiveplayhistoryall'], [1, 0, 1, \&_jivePlayHistoryAll]);
	Slim::Control::Request::addDispatch(['alternativeplaycount', 'jiveplayhistoryactions', '_type', '_trackid'], [1, 0, 1, \&_jivePlayHistoryActions]);
	Slim::Control::Request::addDispatch(['alternativeplaycount', 'jiveplayhistorygroupmode'], [0, 0, 1, \&_jivePlayHistoryGroupMode]);
	Slim::Control::Request::addDispatch(['alternativeplaycount', 'reportplayback', '_mac', '_playername', '_trackid', '_percentplayed'], [0, 0, 1, \&_reportExternalPlayback]);
	Slim::Control::Request::addDispatch(['alternativeplaycount','playhistory'], [0, 1, 1, \&_playHistoryQuery]);
	Slim::Control::Request::addDispatch(['alternativeplaycount','playhistoryplayers'], [0, 1, 1, \&_playHistoryPlayersQuery]);

	Slim::Control::Request::subscribe(\&_setRefreshCBTimer, [['rescan'], ['done']]);
	Slim::Control::Request::subscribe(\&_APCcommandCB,[['mode', 'play', 'stop', 'pause', 'playlist']]);
}

sub postinitPlugin {
	my $class = shift;
	if (Slim::Schema::hasLibrary() && !Slim::Music::Import->stillScanning) {
		initDatabase(1);
	}
	$ratingslight_enabled = Slim::Utils::PluginManager->isEnabled('Plugins::RatingsLight::Plugin');
	main::DEBUGLOG && $log->is_debug && $log->debug('Plugin "Ratings Light" is enabled') if $ratingslight_enabled;

	initPlayHistoryDB() if $prefs->get('playhistory');
	if ($prefs->get('playhistory') && $ratingslight_enabled) {
		Slim::Control::Request::subscribe(\&_ratingsLightChangedCB, [['ratingslight'], ['changedrating']]);
		main::DEBUGLOG && $log->is_debug && $log->debug('Subscribed to RatingsLight changedrating dispatch for play history rating updates.');
	}
	applyPlayHistoryMenus();
}

sub initPrefs {
	$prefs->init({
		apcparentfolderpath => Slim::Utils::OSDetect::dirsFor('prefs'),
		playedthreshold_percent => 30,
		undoskiptimespan => 5,
		autoratingdynamicfactor => 8,
		autoratinglineardelta => 5,
		dbpopdpsvinitial => 1,
		dbpoplmsvalues => 1,
		dbpoplmsminplaycount => 1,
		prescanbackup => 1,
		backuptime => '05:28',
		backup_lastday => '',
		backupsdaystokeep => 30,
		backupfilesmin => 20,
		postscanscheduledelay => 20,
		ignoreCS3skiprequests => 1,
		autoincdpsv_value => 1,
		playhistory => 1,
		playhistory_contextmenu => 1,
		playhistory_homemenu => 1,
		playhistory_maxdisplayitems => 500,
		playhistory_maxdbentries => 0,
		playhistory_jiveextralinelength => 82,
		playhistory_groupminalbum => 3,
		playhistory_groupminartist => 3,
		displayratingchar => 0,
		playhistory_showrawrating => 0,
		playhistory_showinvalidtracks => 1,
		playhistory_jiveshownonameclientid => 0,
		playhistory_groupby => 'none',
		backupexternaldata => 0,
	});

	createAPCfolder();

	$prefs->setValidate(sub {
		return if (!$_[1] || !(-d $_[1]) || (main::ISWINDOWS && !(-d Win32::GetANSIPathName($_[1]))) || !(-d Slim::Utils::Unicode::encode_locale($_[1])));
		my $apcFolderPath = catdir($_[1], 'AlternativePlayCount');
		eval {
			mkdir($apcFolderPath, 0755) unless (-d $apcFolderPath);
		} or do {
			$log->error("Could not create AlternativePlayCount folder in parent folder '$_[1]'! Please make sure that LMS has read/write permissions (755) for the parent folder.");
			return;
		};
		$prefs->set('apcfolderpath', $apcFolderPath);
		return 1;
	}, 'apcparentfolderpath');

	$prefs->set('status_backuprestore', '0'); # 0 = idle, 1 = backup in progress, 2 = restore in progress
	$prefs->set('backuprestoreprogresspercentage', '0');
	$prefs->set('backuprestoreresult', '0'); # 0 = no result, 1 = backup success, 2 = backup error, 3 = restore success, 4 = restore error
	$prefs->set('isTSlegacyBackupFile', 0);

	$prefs->setValidate({'validator' => 'intlimit', 'low' => 0, 'high' => 15}, 'undoskiptimespan');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 1, 'high' => 10}, 'autoratinglineardelta');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 4, 'high' => 8}, 'autoratingdynamicfactor');
	$prefs->setValidate({'validator' => \&isTimeOrEmpty}, 'backuptime');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 1, 'high' => 365}, 'backupsdaystokeep');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 10, 'high' => 90}, 'playedthreshold_percent');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 1, 'high' => 50}, 'dbpoplmsminplaycount');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 1, 'high' => 10}, 'autoincdpsv_value');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 5, 'high' => 600}, 'postscanscheduledelay');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 10, 'high' => 1000}, 'playhistory_maxdisplayitems');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 0, 'high' => 1000000}, 'playhistory_maxdbentries');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 65, 'high' => 150}, 'playhistory_jiveextralinelength');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 2, 'high' => 20}, 'playhistory_groupminalbum');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 2, 'high' => 20}, 'playhistory_groupminartist');

	%itemNames = ('playCount' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DISPLAY_APCPLAYCOUNT'),
				'lastPlayed' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DISPLAY_APCLASTPLAYED'),
				'skipCount' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DISPLAY_APCSKIPCOUNT'),
				'lastSkipped' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DISPLAY_APCLASTSKIPPED'),
				'dynPSval' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DISPLAY_APCDYNPSVAL'),
				'all' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_WEB_RESETVALUE_ALLVALS') );

	$prefs->setChange(sub {
			main::DEBUGLOG && $log->is_debug && $log->debug('Pref for scheduled backups changed. Resetting or killing timer.');
			backupScheduler();
		}, 'scheduledbackups', 'backuptime');

	$prefs->setChange(sub {
			if ($prefs->get('autoincdpsv_interval')) {
				main::DEBUGLOG && $log->is_debug && $log->debug('Pref for autoincdpsv_interval changed. Init autoIncDpsvScheduler.');
				Slim::Utils::Timers::setTimer(undef, time() + 5, \&autoIncDpsvScheduler)
			} else {
				main::DEBUGLOG && $log->is_debug && $log->debug('Pref for autoincdpsv_interval changed. Kill autoIncDpsvScheduler.');
				Slim::Utils::Timers::killTimers(undef, \&autoIncDpsvScheduler);
			}
		}, 'autoincdpsv_interval');

	$prefs->setChange(sub {
			if ($prefs->get('playhistory')) {
				main::DEBUGLOG && $log->is_debug && $log->debug('Pref for playhistory changed. Init DB.');
				initPlayHistoryDB();
				if ($ratingslight_enabled) {
					Slim::Control::Request::subscribe(\&_ratingsLightChangedCB, [['ratingslight'], ['changedrating']]);
				}
			} else {
				main::DEBUGLOG && $log->is_debug && $log->debug('Pref for playhistory changed. Close DB.');
				Slim::Control::Request::unsubscribe(\&_ratingsLightChangedCB);
				Plugins::AlternativePlayCount::Storage->shutdown();
			}
			applyPlayHistoryMenus();
		}, 'playhistory');

	$prefs->setChange(sub {
			main::DEBUGLOG && $log->is_debug && $log->debug('Pref for play history menus changed. Update menus.');
			applyPlayHistoryMenus();
		}, 'playhistory_contextmenu', 'playhistory_homemenu');

	# migrate alternativeplaycount database schema to the latest version
	$prefs->migrate(3, sub {
		_migrateAPCschema(3);
		return 1;
	});
}

sub trackInfoHandler {
	my ($objectType, $infoItem, $client, $url, $track, $remoteMeta, $tags, $filter) = @_;

	# check if remote track is part of online library
	if ((Slim::Music::Info::isRemoteURL($url) == 1) && (!defined($track->extid))) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Track is remote but not part of LMS library. Track URL: '.$url);
		return;
	}
	return if _isNonTrackRow($track);

	my $returnVal = 0;
	my $urlmd5 = $track->urlmd5;
	my ($values, $hadError) = _getAPCTrackValues($urlmd5, $url);
	if (!$values) {
		$log->warn("Couldn't retrieve information for this track.\nCould be part of a (client) playlist whose track references are no longer valid after a *rescan*.\nTrack url = ".$url."\nTrack urlmd5 = ".$urlmd5) unless $hadError;
		return;
	}
	my ($apcPlayCount, $apcLastPlayed, $apcSkipCount, $apcLastSkipped, $dynPSval) = @{$values}{qw(apc_playcount apc_lastplayed apc_skipcount apc_lastskipped apc_dpsv)};
	main::DEBUGLOG && $log->is_debug && $log->debug('track title = '.substr($track->title, 0, 15).' # apcPlayCount = '.Data::Dump::dump($apcPlayCount).' # apcSkipCount = '.Data::Dump::dump($apcSkipCount).' # apcLastPlayed = '.Data::Dump::dump($apcLastPlayed).' # apcLastSkipped = '.Data::Dump::dump($apcLastSkipped).' # apcdynPSval = '.Data::Dump::dump($dynPSval));

	if ($infoItem eq 'playCount') {
		$returnVal = $apcPlayCount;
	}

	if ($infoItem eq 'lastPlayed') {
		if ($apcLastPlayed == 0) {
			$returnVal = string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_NEVER');
		} else {
			$returnVal = Slim::Utils::DateTime::longDateF($apcLastPlayed).", ".Slim::Utils::DateTime::timeF($apcLastPlayed);
		}
	}

	if ($infoItem eq 'skipCount') {
		$returnVal = $apcSkipCount;
	}

	if ($infoItem eq 'lastSkipped') {
		if ($apcLastSkipped == 0) {
			$returnVal = string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_NEVER');
		} else {
			$returnVal = Slim::Utils::DateTime::longDateF($apcLastSkipped).", ".Slim::Utils::DateTime::timeF($apcLastSkipped);
		}
	}

	if ($infoItem eq 'dynPSval') {
		$returnVal = $dynPSval;
	}

	my $displayText = $itemNames{$infoItem}.': '.$returnVal;

	if ($infoItem eq 'all') {
		return if Slim::Music::Import->stillScanning;
		return if $apcPlayCount == 0 && $apcSkipCount == 0 && $dynPSval == 0;
		$displayText = string('PLUGIN_ALTERNATIVEPLAYCOUNT_WEB_RESETVALUE').' '.$itemNames{$infoItem}.' '.string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DISPLAY_RESETFORTHIS').' '.lc(string(uc($objectType)));
	}

	my $isReadOnly = ($infoItem eq 'lastPlayed' || $infoItem eq 'lastSkipped' || ($infoItem eq 'playCount' && $apcPlayCount == 0) || ($infoItem eq 'skipCount' && $apcSkipCount == 0));

	if ($tags->{menuMode}) {
		my $jive = {};
		my $actions = {
			go => {
				player => 0,
				cmd => ['alternativeplaycount', 'resetvalueschoice'],
				params => {
					'objecttype' => $objectType,
					'objectid' => $track->id,
					'infoitem' => $infoItem,
					'urlmd5' => $urlmd5,
				},
			},
		};
		if ($isReadOnly) {
			return {
				type => 'text',
				name => $displayText,
			};
		}

		$jive->{actions} = $actions;
		return {
			type => 'redirect',
			name => $displayText,
			jive => $jive,
		};

	} else {

		my $item = {
			type => 'text',
			name => $displayText,
			objectid => $track->id,
			objecttype => $objectType,
			infoitem => $infoItem,
			urlmd5 => $urlmd5,
		};
		unless ($isReadOnly) {
			$item->{'web'} = {
				'type' => 'htmltemplate',
				'value' => 'plugins/AlternativePlayCount/html/displayapcvalues.html',
			};
		}

		delete $item->{type};

		if ($isReadOnly) {
			$item->{type} = 'text';
			return $item;
		} else {
			$item->{url} = \&resetValChoiceVFD;
			$item->{passthrough} = [$objectType, $track->id, $infoItem, $urlmd5];
		}

		$item->{items} = [{
			name => string('PLUGIN_ALTERNATIVEPLAYCOUNT_WEB_RESETVALUE').' '.$itemNames{$infoItem}.' '.string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DISPLAY_RESETFORTHIS').' '.lc(string(uc($objectType))),
			url => \&resetValVFD,
			passthrough => [$objectType, $track->id, $infoItem, $urlmd5],
		}];
		return $item;
	}
}


## reset value(s)

sub registerBatchResetContextMenus {
	Slim::Menu::AlbumInfo->registerInfoProvider(zzzz_apcplaycountalbumbatchreset => (
		after => 'bottom',
		func => sub { return objectInfoHandler('album', 'playCount', @_); }
	));
	Slim::Menu::AlbumInfo->registerInfoProvider(zzzz_apcskipcountalbumbatchreset => (
		after => 'zzzz_apcplaycountalbumbatchreset',
		func => sub { return objectInfoHandler('album', 'skipCount', @_); }
	));
	Slim::Menu::AlbumInfo->registerInfoProvider(zzzz_apcdynpsvalalbumbatchreset => (
		after => 'zzzz_apcskipcountalbumbatchreset',
		func => sub { return objectInfoHandler('album', 'dynPSval', @_); }
	));
	Slim::Menu::AlbumInfo->registerInfoProvider(zzzz_apccompletealbumbatchreset => (
		after => 'zzzz_apcdynpsvalalbumbatchreset',
		func => sub { return objectInfoHandler('album', 'all', @_); }
	));

	Slim::Menu::ArtistInfo->registerInfoProvider(zzzz_apcplaycountartistbatchreset => (
		after => 'bottom',
		func => sub { return objectInfoHandler('artist', 'playCount', @_); }
	));
	Slim::Menu::ArtistInfo->registerInfoProvider(zzzz_apcskipcountartistbatchreset => (
		after => 'zzzz_apcplaycountartistbatchreset',
		func => sub { return objectInfoHandler('artist', 'skipCount', @_); }
	));
	Slim::Menu::ArtistInfo->registerInfoProvider(zzzz_apcdynpsvalartistbatchreset => (
		after => 'zzzz_apcskipcountartistbatchreset',
		func => sub { return objectInfoHandler('artist', 'dynPSval', @_); }
	));
	Slim::Menu::ArtistInfo->registerInfoProvider(zzzz_apccompleteartistbatchreset => (
		after => 'zzzz_apcdynpsvalartistbatchreset',
		func => sub { return objectInfoHandler('artist', 'all', @_); }
	));

	Slim::Menu::GenreInfo->registerInfoProvider(zzzz_apcplaycountgenrebatchreset => (
		after => 'bottom',
		func => sub { return objectInfoHandler('genre', 'playCount', @_); }
	));
	Slim::Menu::GenreInfo->registerInfoProvider(zzzz_apcskipcountgenrebatchreset => (
		after => 'zzzz_apcplaycountgenrebatchreset',
		func => sub { return objectInfoHandler('genre', 'skipCount', @_); }
	));
	Slim::Menu::GenreInfo->registerInfoProvider(zzzz_apcdynpsvalgenrebatchreset => (
		after => 'zzzz_apcskipcountgenrebatchreset',
		func => sub { return objectInfoHandler('genre', 'dynPSval', @_); }
	));
	Slim::Menu::GenreInfo->registerInfoProvider(zzzz_apccompletegenrebatchreset => (
		after => 'zzzz_apcdynpsvalgenrebatchreset',
		func => sub { return objectInfoHandler('genre', 'all', @_); }
	));

	Slim::Menu::PlaylistInfo->registerInfoProvider(zzzz_apcplaycountplaylistbatchreset => (
		after => 'bottom',
		func => sub { return objectInfoHandler('playlist', 'playCount', @_); }
	));
	Slim::Menu::PlaylistInfo->registerInfoProvider(zzzz_apcskipcountplaylistbatchreset => (
		after => 'zzzz_apcplaycountplaylistbatchreset',
		func => sub { return objectInfoHandler('playlist', 'skipCount', @_); }
	));
	Slim::Menu::PlaylistInfo->registerInfoProvider(zzzz_apcdynpsvalplaylistbatchreset => (
		after => 'zzzz_apcskipcountplaylistbatchreset',
		func => sub { return objectInfoHandler('playlist', 'dynPSval', @_); }
	));
	Slim::Menu::PlaylistInfo->registerInfoProvider(zzzz_apccompleteplaylistbatchreset => (
		after => 'zzzz_apcdynpsvalplaylistbatchreset',
		func => sub { return objectInfoHandler('playlist', 'all', @_); }
	));

	Slim::Menu::YearInfo->registerInfoProvider(zzzz_apcplaycountyearbatchreset => (
		after => 'bottom',
		func => sub { return objectInfoHandler('year', 'playCount', @_); }
	));
	Slim::Menu::YearInfo->registerInfoProvider(zzzz_apcskipcountyearbatchreset => (
		after => 'zzzz_apcplaycountyearbatchreset',
		func => sub { return objectInfoHandler('year', 'skipCount', @_); }
	));
	Slim::Menu::YearInfo->registerInfoProvider(zzzz_apcdynpsvalyearbatchreset => (
		after => 'zzzz_apcskipcountyearbatchreset',
		func => sub { return objectInfoHandler('year', 'dynPSval', @_); }
	));
	Slim::Menu::YearInfo->registerInfoProvider(zzzz_apccompleteyearbatchreset => (
		after => 'zzzz_apcdynpsvalyearbatchreset',
		func => sub { return objectInfoHandler('year', 'all', @_); }
	));
	Slim::Menu::YearInfo->registerInfoProvider(zzzz_apcplaycountdecadebatchreset => (
		after => 'zzzz_apcdynpsvalyearbatchreset',
		func => sub { return objectInfoHandler('decade', 'playCount', @_); }
	));
	Slim::Menu::YearInfo->registerInfoProvider(zzzz_apcskipcountdecadebatchreset => (
		after => 'zzzz_apcplaycountdecadebatchreset',
		func => sub { return objectInfoHandler('decade', 'skipCount', @_); }
	));
	Slim::Menu::YearInfo->registerInfoProvider(zzzz_apcdynpsvaldecadebatchreset => (
		after => 'zzzz_apcskipcountdecadebatchreset',
		func => sub { return objectInfoHandler('decade', 'dynPSval', @_); }
	));
	Slim::Menu::YearInfo->registerInfoProvider(zzzz_apccompletedecadebatchreset => (
		after => 'zzzz_apcdynpsvaldecadebatchreset',
		func => sub { return objectInfoHandler('decade', 'all', @_); }
	));
}

sub objectInfoHandler { # reset values for artists, albums, genres, years, decades, playlists
	my ($objectType, $infoItem, $client, $url, $obj, $remoteMeta, $tags) = @_;
	$tags ||= {};
	main::DEBUGLOG && $log->is_debug && $log->debug('objectType = '.$objectType.' ## infoItem = '.$infoItem.' ## url = '.Data::Dump::dump($url));

	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Not available until library scan is completed');
		return;
	}

	my $objectID = ($objectType eq 'year' || $objectType eq 'decade') ? $obj : $obj->id;
	main::DEBUGLOG && $log->is_debug && $log->debug('objectID = '.Data::Dump::dump($objectID).' ## objectName = '.(($objectType eq 'year' || $objectType eq 'decade') ? Data::Dump::dump($obj) : Data::Dump::dump($obj->name)));

	my $menuItemSuffix;
	if ($objectType eq 'decade') {
		$objectID = floor($obj/10) * 10 + 0;
		$menuItemSuffix = string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DISPLAY_RESETFOR').' '.$objectID.'s';
	} else {
		$menuItemSuffix = string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DISPLAY_RESETFORTHIS').' '.lc(string(uc($objectType)));
	}
	my $menuItemTitle = string('PLUGIN_ALTERNATIVEPLAYCOUNT_WEB_RESETVALUE').' '.$itemNames{$infoItem}.' '.$menuItemSuffix;

	if ($tags->{menuMode}) {
		return {
			type => 'redirect',
			name => $menuItemTitle,
			jive => {
				actions => {
					go => {
						player => 0,
						cmd => ['alternativeplaycount', 'resetvalueschoice'],
						params => {
							'objecttype' => $objectType,
							'objectid' => $objectID,
							'infoitem' => $infoItem,
						},
					},
				}
			},
			favorites => 0,
		};
	} else {
		my $item = {
			type => 'text',
			name => $menuItemTitle,
			objecttype => $objectType,
			objectid => $objectID,
			infoitem => $infoItem,
			web => {
				'type' => 'htmltemplate',
				'value' => 'plugins/AlternativePlayCount/html/batchreset.html'
			},
		};

		return $item;
	}
}

sub resetValuesWeb {
	my ($client, $params, $callback, $httpClient, $response) = @_;

	my $objectType = $params->{objecttype};
	my $objectID = $params->{objectid};
	my $infoItem = $params->{infoitem};
	my $action = $params->{action};
	my $urlmd5 = $params->{urlmd5};
	$params->{name} = $itemNames{$infoItem};
	$params->{objectid} = $objectID;
	$params->{objecttype} = $objectType;
	$params->{infoitem} = $infoItem;
	$params->{suffix} = string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DISPLAY_RESETFORTHIS').' '.($objectType eq 'decade' ? string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DECADE') : lc(string(uc($objectType))));
	$params->{urlmd5} = $urlmd5;
	main::DEBUGLOG && $log->is_debug && $log->debug('name = '.$itemNames{$infoItem}.' ## objectType = '.$objectType.' ## objectID = '.$objectID.' ## urlmd5 = '.Data::Dump::dump($urlmd5));

	if (Slim::Music::Import->stillScanning) {
		$params->{unavailablemsg} = string('PLUGIN_ALTERNATIVEPLAYCOUNT_RESETVALUE_SCANNING');
	} elsif ($action) {
		resetValues($objectType, $objectID, $infoItem, $urlmd5);
		$params->{resetdone} = 1;
		main::INFOLOG && $log->is_info && $log->info('Going to reset '.$itemNames{$infoItem}." for $objectType with ID: ".$objectID);
	}
	return Slim::Web::HTTP::filltemplatefile('plugins/AlternativePlayCount/html/resetvalues.html', $params);
}

sub resetValuesChoiceJive {
	my $request = shift;
	my $client = $request->client();

	if (!$request->isQuery([['alternativeplaycount'],['resetvalueschoice']])) {
		$log->warn('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}
	if (!defined $client) {
		$log->warn('client required!');
		$request->setStatusNeedsClient();
		return;
	}

	if (Slim::Music::Import->stillScanning) {
		_jivePlayHistoryUnavailable($request, 'PLUGIN_ALTERNATIVEPLAYCOUNT_RESETVALUE_SCANNING');
		return;
	}

	my $objectType = $request->getParam('objecttype');
	my $objectID = $request->getParam('objectid');
	my $infoItem = $request->getParam('infoitem');
	my $urlmd5 = $request->getParam('urlmd5');
	main::DEBUGLOG && $log->is_debug && $log->debug('objecttype = '.$objectType.' ## infoItem = '.$infoItem.' ## objectid = '.$objectID.' ## urlmd5 = '.Data::Dump::dump($urlmd5));

	my $action = {
		'do' => {
			'player' => 0,
			'cmd' => ['alternativeplaycount', 'resetvalues'],
			params => {
				'objecttype' => $objectType,
				'objectid' => $objectID,
				'infoitem' => $infoItem,
				'urlmd5' => $urlmd5,
			},
		},
		'play' => {
			'player' => 0,
			'cmd' => ['alternativeplaycount', 'resetvalues'],
			params => {
				'objecttype' => $objectType,
				'objectid' => $objectID,
				'infoitem' => $infoItem,
				'urlmd5' => $urlmd5,
			},
		},
	};

	my $windowTitle = string('PLUGIN_ALTERNATIVEPLAYCOUNT_WEB_RESETVALUE').' '.$itemNames{$infoItem};
	my $displayText = $windowTitle.' '.string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DISPLAY_RESETFORTHIS').' '.($objectType eq 'decade' ? string('PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_DECADE') : lc(string(uc($objectType))));

	$request->addResultLoop('item_loop', 0, 'text', $displayText);
	$request->addResultLoop('item_loop', 0, 'type', 'redirect');
	$request->addResultLoop('item_loop', 0, 'actions', $action);
	$request->addResultLoop('item_loop', 0, 'nextWindow', 'parent');
	$request->addResult('window', {text => $windowTitle});

	$request->addResult('offset', 0);
	$request->addResult('count', 1);
	$request->setStatusDone();
}

sub resetValuesJive {
	my $request = shift;

	if (!$request->isQuery([['alternativeplaycount'],['resetvalues']])) {
		$log->warn('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}
	my $objectType = lc($request->getParam('objecttype') // '');
	my $infoItem = $resetInfoItemsLC{lc($request->getParam('infoitem') // '')};
	my $objectID = $request->getParam('objectid');
	my $urlmd5 = $request->getParam('urlmd5');
	main::DEBUGLOG && $log->is_debug && $log->debug('objecttype = '.Data::Dump::dump($objectType).' ## infoItem = '.Data::Dump::dump($infoItem).' ## objectid = '.Data::Dump::dump($objectID).' ## urlmd5 = '.Data::Dump::dump($urlmd5));

	if (!$resetObjectTypes{$objectType // ''} || !$resetInfoItems{$infoItem // ''} || !defined($objectID) || $objectID !~ /^\d+$/) {
		$log->warn('resetvalues: missing or invalid parameters');
		$request->setStatusBadParams();
		return;
	}

	$urlmd5 = undef if defined($urlmd5) && $urlmd5 !~ /^[a-f0-9]{32}$/i;

	return if _apiGuard($request, 'affected', 0, 1);

	my $affected = resetValues($objectType, $objectID, $infoItem, $urlmd5);
	$request->addResult('affected', $affected // 0);

	$request->setStatusDone();
}

sub resetValVFD {
	my ($client, $callback, $params, $objectType, $objectID, $infoItem, $urlmd5) = @_;
	main::DEBUGLOG && $log->is_debug && $log->debug('infoItem = '.$infoItem);
	main::DEBUGLOG && $log->is_debug && $log->debug('urlmd5 = '.$urlmd5);

	resetValues($objectType, $objectID, $infoItem, $urlmd5);
	my $cbtext = string(Slim::Music::Import->stillScanning ? 'PLUGIN_ALTERNATIVEPLAYCOUNT_RESETVALUE_SCANNING' : 'PLUGIN_ALTERNATIVEPLAYCOUNT_RESETVALUE_CB');
	$callback->([{
		type => 'text',
		name => $cbtext,
		showBriefly => 1, popback => 3,
		favorites => 0, refresh => 1,
	}]);
}

sub resetValues {
	my ($objectType, $objectID, $infoItem, $urlmd5) = @_;
	main::DEBUGLOG && $log->is_debug && $log->debug('objectType = '.Data::Dump::dump($objectType).' ## objectID = '.Data::Dump::dump($objectID).' ## infoItem = '.Data::Dump::dump($infoItem).' ## url = '.Data::Dump::dump($urlmd5));

	return if (!$objectType || !$objectID || !$infoItem);
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Resetting values is not available until library scan is completed');
		return;
	}

	my $setClause;
	if ($infoItem eq 'playCount') {
		$setClause = "set playCount = null, lastPlayed = null";
	} elsif ($infoItem eq 'skipCount') {
		$setClause = "set skipCount = null, lastSkipped = null";
	} elsif ($infoItem eq 'dynPSval') {
		$setClause = "set dynPSval = null";
	} elsif ($infoItem eq 'all') {
		$setClause = "set playCount = null, lastPlayed = null, skipCount = null, lastSkipped = null, dynPSval = null";
	}
	return if !$setClause;

	my $dbh = Slim::Schema->dbh;
	my $affected;

	if ($objectType eq 'track') {
		my $track = Slim::Schema->find('Track', $objectID);
		return unless $track;
		$urlmd5 = $track->urlmd5 unless $urlmd5 && $urlmd5 =~ /^[a-f0-9]{32}$/i;
		$affected = _updateAPCbyUrlmd5OrUrl($setClause, $urlmd5, $track->url);
	} elsif ($objectType eq 'album') {
		$affected = eval { $dbh->do("update alternativeplaycount $setClause where alternativeplaycount.urlmd5 in (select tracks.urlmd5 from tracks where tracks.album = ?) or alternativeplaycount.url in (select tracks.url from tracks where tracks.album = ?)", undef, $objectID, $objectID) };
	} elsif ($objectType eq 'artist') {
		$affected = eval { $dbh->do("update alternativeplaycount $setClause where alternativeplaycount.urlmd5 in (select tracks.urlmd5 from tracks join contributor_track on contributor_track.track = tracks.id where contributor_track.role in (1,5,6) and contributor_track.contributor = ?) or alternativeplaycount.url in (select tracks.url from tracks join contributor_track on contributor_track.track = tracks.id where contributor_track.role in (1,5,6) and contributor_track.contributor = ?)", undef, $objectID, $objectID) };
	} elsif ($objectType eq 'genre') {
		$affected = eval { $dbh->do("update alternativeplaycount $setClause where alternativeplaycount.urlmd5 in (select tracks.urlmd5 from tracks join genre_track on genre_track.track = tracks.id where genre_track.genre = ?) or alternativeplaycount.url in (select tracks.url from tracks join genre_track on genre_track.track = tracks.id where genre_track.genre = ?)", undef, $objectID, $objectID) };
	} elsif ($objectType eq 'playlist') {
		$affected = eval { $dbh->do("update alternativeplaycount $setClause where alternativeplaycount.urlmd5 in (select tracks.urlmd5 from tracks join playlist_track on tracks.url = playlist_track.track where playlist_track.playlist = ?) or alternativeplaycount.url in (select tracks.url from tracks join playlist_track on tracks.url = playlist_track.track where playlist_track.playlist = ?)", undef, $objectID, $objectID) };
	} elsif ($objectType eq 'year') {
		my $yearValue = $objectID + 0;
		$affected = eval { $dbh->do("update alternativeplaycount $setClause where alternativeplaycount.urlmd5 in (select tracks.urlmd5 from tracks where ifnull(tracks.year, 0) = $yearValue) or alternativeplaycount.url in (select tracks.url from tracks where ifnull(tracks.year, 0) = $yearValue)") };
	} elsif ($objectType eq 'decade') {
		my $decadeStart = $objectID + 0;
		$affected = eval { $dbh->do("update alternativeplaycount $setClause where alternativeplaycount.urlmd5 in (select tracks.urlmd5 from tracks where ifnull(tracks.year, 0) >= $decadeStart and ifnull(tracks.year, 0) <= ($decadeStart + 9)) or alternativeplaycount.url in (select tracks.url from tracks where ifnull(tracks.year, 0) >= $decadeStart and ifnull(tracks.year, 0) <= ($decadeStart + 9))") };
	}
	if ($@) { $log->error("Database error: $@"); }
	main::DEBUGLOG && $log->is_debug && $log->debug("Finished resetting $infoItem for $objectType with ID: ".$objectID);
	return ($affected && $affected > 0) ? $affected + 0 : 0;
}

sub _apiGuard {
	my ($request, $zeroKey, $needsPlayHistory, $checkScanning) = @_;
	if ($needsPlayHistory && !$prefs->get('playhistory')) {
		$request->addResult('playhistory_enabled', 0);
	} elsif ($checkScanning && Slim::Music::Import->stillScanning) {
		$request->addResult('scanning', 1);
	} else {
		return 0;
	}
	$request->addResult($zeroKey, 0);
	$request->setStatusDone();
	return 1;
}

sub _getAPCTrackValues {
	my ($urlmd5, $url) = @_;
	my $dbh = Slim::Schema->dbh;
	my $sql = 'select ifnull(playCount, 0), ifnull(lastPlayed, 0), ifnull(skipCount, 0), ifnull(lastSkipped, 0), ifnull(dynPSval, 0) from alternativeplaycount where ';
	my $row = eval {
		my $r = $dbh->selectrow_arrayref($sql.'urlmd5 = ?', undef, $urlmd5);
		$r = $dbh->selectrow_arrayref($sql.'url = ?', undef, $url) if !$r;
		$r;
	};
	if ($@) {
		$log->error("Database error: $@");
		return (undef, 1);
	}
	return (undef, 0) unless $row;
	return ({
		apc_playcount => $row->[0],
		apc_lastplayed => $row->[1],
		apc_skipcount => $row->[2],
		apc_lastskipped => $row->[3],
		apc_dpsv => $row->[4],
	}, 0);
}

sub _trackValuesQuery {
	my $request = shift;

	if (!$request->isQuery([['alternativeplaycount'],['trackvalues']])) {
		$log->warn('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}

	return if _apiGuard($request, 'found', 0, 1);

	my $trackID = $request->getParam('track_id');
	my $urlmd5Param = $request->getParam('urlmd5');
	my $track;
	if (defined($trackID) && $trackID =~ /^\d+$/) {
		$track = Slim::Schema->find('Track', $trackID);
	} elsif (defined($urlmd5Param) && $urlmd5Param =~ /^[a-f0-9]{32}$/i) {
		my ($id) = Slim::Schema->dbh->selectrow_array('select id from tracks where urlmd5 = ?', undef, lc($urlmd5Param));
		$track = Slim::Schema->find('Track', $id) if $id;
	} else {
		$log->warn('trackvalues: track_id or urlmd5 required');
		$request->setStatusBadParams();
		return;
	}

	if (!$track || _isNonTrackRow($track)) {
		$request->setStatusBadParams();
		return;
	}

	my $url = $track->url;
	if (Slim::Music::Info::isRemoteURL($url) && !defined($track->extid)) {
		$request->addResult('found', 0);
		$request->setStatusDone();
		return;
	}

	my $urlmd5 = $track->urlmd5;
	my ($values, $hadError) = _getAPCTrackValues($urlmd5, $url);
	if ($hadError) {
		$request->setStatusBadParams();
		return;
	}

	$request->addResult('track_id', $track->id);
	$request->addResult('urlmd5', $urlmd5);
	if (!$values) {
		$request->addResult('found', 0);
		$request->setStatusDone();
		return;
	}

	$request->addResult('found', 1);
	$request->addResult($_, $values->{$_}) foreach qw(apc_playcount apc_lastplayed apc_skipcount apc_lastskipped apc_dpsv);
	$request->setStatusDone();
}


## mark as played or skipped

sub _APCcommandCB {
	my $request = shift;
	my $client = $request->client();

	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Access to APC table blocked until library scan is completed.');
		if ($client) {
			Slim::Utils::Timers::killTimers($client, \&markAsPlayed);
			_clearPluginData($client, 'currentTrackURL', 'currentTrackURLmd5', 'currentTrackMBID', 'markedAsPlayed');
		}
		return;
	}

	if (!defined $client) {
		main::DEBUGLOG && $log->is_debug && $log->debug('No client. Exiting APCcommandCB');
		return;
	}

	my $clientID = $client->id();
	main::DEBUGLOG && $log->is_debug && $log->debug('Received command "'.$request->getRequestString().'" from client "'.$client->name.'" - "'.$clientID.'" (source: '.($request->source // 'undef').')');
	my $track = Slim::Player::Playlist::track($client);

	if (defined $track) {
		if (!defined($track->url)) {
			$log->warn('No track url. Exiting.');
			return;
		}

		# check if remote track is part of online library
		if ((Slim::Music::Info::isRemoteURL($track->url) == 1) && (!defined($track->extid))) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Track is remote but not part of LMS library. Track URL: '.$track->url);
			return;
		}
		return if _isNonTrackRow($track);

		my $currentTrackURL = $track->url;
		my $currentTrackURLmd5 = $track->urlmd5 || md5_hex($currentTrackURL);
		my $currentTrackMBID = getTrackMBID($track) || '';
		my $previousTrackURL = $client->pluginData('currentTrackURL');
		my $previousTrackURLmd5 = $client->pluginData('currentTrackURLmd5');
		my $previousTrackMBID = $client->pluginData('currentTrackMBID');

		main::DEBUGLOG && $log->is_debug && $log->debug('Current track on client "'.$clientID.'" is '.$currentTrackURL.' with urlmd5 = '.$currentTrackURLmd5.' and MusicBrainz ID = '.Data::Dump::dump($currentTrackMBID));
		main::DEBUGLOG && $log->is_debug && $log->debug('Previous track on client "'.$clientID.'" is '.Data::Dump::dump($previousTrackURL).' with urlmd5 = '.Data::Dump::dump($previousTrackURLmd5).' and MusicBrainz ID = '.Data::Dump::dump($previousTrackMBID));
		main::DEBUGLOG && $log->is_debug && $log->debug('Current song on client "'.$clientID.'": title = "'.($track->title // '').'" - index = '.Slim::Player::Source::playingSongIndex($client).' - markedAsPlayed = '.Data::Dump::dump($client->pluginData('markedAsPlayed')));

		# check if CustomSkip3 requested this skip
		if ($prefs->get('ignoreCS3skiprequests') && $request->getRequestString() && $request->getRequestString() =~ 'playlist deleteitem' && $request->source && $request->source =~ 'PLUGIN_CUSTOMSKIP3') {
			if ($request->getParamsCopy()->{'lastCustomSkippedTrackURLmd5'}) {
				main::DEBUGLOG && $log->is_debug && $log->debug("skip requested by CustomSkip3 plugin for track: ".$previousTrackURL);
				$client->pluginData('lastCustomSkippedTrackURLmd5' => $request->getParamsCopy()->{'lastCustomSkippedTrackURLmd5'});
			}
		}

		## newsong
		if ($request->isCommand([['playlist'],['newsong']])) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Received "newsong" callback.');
			# stop the previous timer for this client
			Slim::Utils::Timers::killTimers($client, \&markAsPlayed);

			my $currentSongID = Scalar::Util::refaddr(Slim::Player::Source::playingSong($client)) // '';
			my $previousSongID = $client->pluginData('currentSongID') // '';

			main::DEBUGLOG && $log->is_debug && $log->debug('songID = '.($currentSongID || 'undef').' - previous songID = '.($previousSongID || 'undef'));

			if (defined($previousTrackURLmd5) && $currentTrackURLmd5 eq $previousTrackURLmd5) {
				if ($currentSongID ne $previousSongID) {
					# same track played again (new song object, e.g. repeat one), so it may be counted as played again
					main::DEBUGLOG && $log->is_debug && $log->debug('Same track but new song object (e.g. repeat one or restart). Can be counted as played again. markedAsPlayed was '.Data::Dump::dump($client->pluginData('markedAsPlayed')));
					_clearPluginData($client, 'markedAsPlayed', 'lastCustomSkippedTrackURLmd5', 'skipWithoutCountTrackURLmd5');
				} else {
					main::DEBUGLOG && $log->is_debug && $log->debug('Same track and same song object, probably an in-song jump. Not a new play.');
				}
			}

			# compare the urlmd5 of the current track with the previous one because jumping inside a track also triggers a newsong event
			if (!defined($previousTrackURLmd5) || ($currentTrackURLmd5 ne $previousTrackURLmd5)) {
				main::DEBUGLOG && $log->is_debug && $log->debug('previousTrackURL = '.Data::Dump::dump($previousTrackURL));
				main::DEBUGLOG && $log->is_debug && $log->debug('previousTrackURLmd5 = '.Data::Dump::dump($previousTrackURLmd5).' -- lastCustomSkippedTrackURLmd5 = '.Data::Dump::dump($client->pluginData('lastCustomSkippedTrackURLmd5')));

				# if the previous track was not marked as played, mark it as skipped (unless an exception applies)
				if (defined($previousTrackURLmd5) && (!defined($client->pluginData('markedAsPlayed')) || $client->pluginData('markedAsPlayed') ne $previousTrackURLmd5)) {
					# DFS requested that this skip is not counted
					if ($client->pluginData('skipWithoutCountTrackURLmd5') && $client->pluginData('skipWithoutCountTrackURLmd5') eq $previousTrackURLmd5) {
						main::INFOLOG && $log->is_info && $log->info("DarkFlatSkin requested to skip without counting. Not marking this track as skipped in the database: ".$previousTrackURL);
						_clearPluginData($client, 'skipWithoutCountTrackURLmd5');
					# do not count the skip if the APC preference to ignore CustomSkip3 skips is enabled
					} elsif ($prefs->get('ignoreCS3skiprequests') && $client->pluginData('lastCustomSkippedTrackURLmd5') && $client->pluginData('lastCustomSkippedTrackURLmd5') eq $previousTrackURLmd5) {
						main::INFOLOG && $log->is_info && $log->info("Ignoring skip requested by CustomSkip3 (APC preference). Not marking this track as skipped in the database: ".$previousTrackURL);
						_clearPluginData($client, 'lastCustomSkippedTrackURLmd5');
					} else {
						markAsSkipped($client, $previousTrackURL, $previousTrackURLmd5, $previousTrackMBID);
					}
				} elsif (defined($previousTrackURLmd5)) {
					main::DEBUGLOG && $log->is_debug && $log->debug('Previous track was already marked as played, so it is not marked as skipped.');
				}

				_clearPluginData($client, 'markedAsPlayed', 'lastCustomSkippedTrackURLmd5', 'skipWithoutCountTrackURLmd5');
				$client->pluginData('currentTrackURL' => $currentTrackURL);
				$client->pluginData('currentTrackURLmd5' => $currentTrackURLmd5);
				$client->pluginData('currentTrackMBID' => $currentTrackMBID);
			}

			$client->pluginData('currentSongID' => $currentSongID);
			startPlayCountTimer($client, $track);
		}

		## play
		if (($request->isCommand([['playlist'],['play']])) || ($request->isCommand([['mode','play']]))) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Received "play" or "mode play" callback. playmode = '.Slim::Player::Source::playmode($client));
			_resumePlayCountTimer($client, $track, $currentTrackURLmd5);
		}

		## pause
		if ($request->isCommand([['pause']]) || $request->isCommand([['mode'],['pause']])) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Received "pause" or "mode pause" callback.');
			my $playmode = Slim::Player::Source::playmode($client);
			main::DEBUGLOG && $log->is_debug && $log->debug('playmode = '.$playmode);

			if ($playmode eq 'pause') {
				Slim::Utils::Timers::killTimers($client, \&markAsPlayed);
			} elsif ($playmode eq 'play') {
				_resumePlayCountTimer($client, $track, $currentTrackURLmd5);
			}
		}

		## stop
		if ($request->isCommand([["stop"]]) || $request->isCommand([['mode'],['stop']]) || $request->isCommand([['playlist'],['stop']]) || $request->isCommand([['playlist'],['clear']]) || $request->isCommand([['power']])) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Received "stop", "clear" or "power" callback. Stopping the timer and clearing the song ID. The track state is kept for skip detection. markedAsPlayed = '.Data::Dump::dump($client->pluginData('markedAsPlayed')).' - currentTrackURLmd5 = '.Data::Dump::dump($client->pluginData('currentTrackURLmd5')).' - currentSongID = '.Data::Dump::dump($client->pluginData('currentSongID')));
			Slim::Utils::Timers::killTimers($client, \&markAsPlayed);
			_clearPluginData($client, 'currentSongID');
		}
	}
}

sub startPlayCountTimer {
	my ($client, $track) = @_;

	main::DEBUGLOG && $log->is_debug && $log->debug('startPlayCountTimer for "'.($track->title // '').'" - urlmd5 = '.Data::Dump::dump($track->urlmd5).' - markedAsPlayed = '.Data::Dump::dump($client->pluginData('markedAsPlayed')));

	# check whether the track has already been marked as played
	if ($client->pluginData('markedAsPlayed') && $client->pluginData('markedAsPlayed') eq $track->urlmd5) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Song has already been marked as played in this session. No timer started.');
		return;
	}

	my $playedThreshold_percent = ($prefs->get('playedthreshold_percent') || 20) / 100;
	my $songProgress = Slim::Player::Source::progress($client);
	main::DEBUGLOG && $log->is_debug && $log->debug('playedThreshold_percent = '.($playedThreshold_percent * 100).'% -- songProgress so far = '.(sprintf "%.1f", ($songProgress * 100)).'%');

	if ($songProgress >= $playedThreshold_percent) {
		main::DEBUGLOG && $log->is_debug && $log->debug('songProgress >= playedThreshold_percent. Will mark song as played.');
		markAsPlayed($client, $track);
	} else {
		my $songDuration = $track->secs;
		my $remainingThresholdTime = $songDuration * $playedThreshold_percent - $songDuration * $songProgress;
		main::DEBUGLOG && $log->is_debug && $log->debug('songDuration = '.$songDuration.' seconds -- remainingThresholdTime = '.(sprintf "%.1f", $remainingThresholdTime).' seconds');

		# start the timer for the current song
		Slim::Utils::Timers::setTimer($client, time() + $remainingThresholdTime, \&markAsPlayed, $track);
	}
}

sub _resumePlayCountTimer {
	my ($client, $track, $trackURLmd5) = @_;

	# the progress is only reliable if the playing song is the one being tracked
	my $playingSongID = Scalar::Util::refaddr(Slim::Player::Source::playingSong($client)) // '';
	if ($playingSongID && $playingSongID eq ($client->pluginData('currentSongID') // '') && $trackURLmd5 eq ($client->pluginData('currentTrackURLmd5') // '')) {
		startPlayCountTimer($client, $track);
	} else {
		main::DEBUGLOG && $log->is_debug && $log->debug('Playing song is not the tracked song. Progress is unreliable here, so the newsong callback will start the play count timer.');
	}
}

sub markAsPlayed {
	my ($client, $track) = @_;

	# timer may fire after a scan has started. Skip play history and APC table
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Library scan in progress. Not marking track as played.');
		return;
	}

	my $trackURL = $track->url;
	my $trackURLmd5 = $track->urlmd5;
	my $trackMBID = getTrackMBID($track) || '';
	my $dbh = Slim::Schema->dbh;

	# if the track was skipped very recently => undo last skip count increment
	# and correct dynamic played/skipped value BEFORE increasing it
	undoLastSkipCountIncrement($client, $track);

	main::INFOLOG && $log->is_info && $log->info('Marking track with url "'.$trackURL.'" as played. urlmd5 = '.Data::Dump::dump($trackURLmd5));
	$client->pluginData('markedAsPlayed' => $trackURLmd5);
	my $lastPlayed = int(time());

	if ($prefs->get('playhistory')) {
		Plugins::AlternativePlayCount::Storage->addPlayEntry({
			url => $trackURL,
			urlmd5 => $trackURLmd5,
			musicbrainz_id => $trackMBID,
			played => $lastPlayed,
			rating => _getCurrentRatingValue($track),
			remote => (Slim::Music::Info::isRemoteURL($trackURL) ? 1 : 0),
			client_id => $client->id,
		});
		Plugins::AlternativePlayCount::Storage->savePlayer({
			mac => $client->id,
			name => $client->name,
			model => $client->model,
			last_seen => $lastPlayed,
		});
	}

	# get previous APC play count for auto-rating baseline rating
	my $baselineRatingPlayCount;
	if ($prefs->get('autorating') && $prefs->get('baselinerating')) {
		eval {
			my $APCplaycount = $dbh->selectcol_arrayref("select ifnull(alternativeplaycount.playCount, 0) from alternativeplaycount where alternativeplaycount.urlmd5 = ?", undef, $trackURLmd5);
			$baselineRatingPlayCount = $APCplaycount->[0];
			if (!defined($baselineRatingPlayCount)) {
				$APCplaycount = $dbh->selectcol_arrayref("select ifnull(alternativeplaycount.playCount, 0) from alternativeplaycount where alternativeplaycount.url = ?", undef, $trackURL);
				$baselineRatingPlayCount = $APCplaycount->[0];
			}
		};
		if ($@) { $log->error("Database error: $@"); }
		main::DEBUGLOG && $log->is_debug && $log->debug('previous APC play count for baseline rating = '.Data::Dump::dump($baselineRatingPlayCount));
	}

	if ($prefs->get('allmusicbrainzidversions')) {
		if ($trackMBID && $trackMBID !~ /^[a-zA-Z0-9\-]+$/) {
			$log->error("Falling back to urlmd5. Invalid MBID format: $trackMBID");
			$trackMBID = '';
		}
		if ($trackMBID) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Updating APC play count for ALL tracks with MusicBrainz ID = '.Data::Dump::dump($trackMBID));
			eval { $dbh->do("update alternativeplaycount set playCount = ifnull(playCount, 0) + 1, lastPlayed = ? where musicbrainz_id = ?", undef, $lastPlayed, $trackMBID) };
			if ($@) { $log->error("Database error: $@"); }
		} else {
			_updateAPCbyUrlmd5OrUrl("set playCount = ifnull(playCount, 0) + 1, lastPlayed = ?", $trackURLmd5, $trackURL, $lastPlayed);
		}
	} else {
		_updateAPCbyUrlmd5OrUrl("set playCount = ifnull(playCount, 0) + 1, lastPlayed = ?", $trackURLmd5, $trackURL, $lastPlayed);
	}

	_setDynamicPlayedSkippedValue($trackURL, $trackURLmd5, $trackMBID, 1);
	_setAutoRatingValue($client, $track, 1, $baselineRatingPlayCount) if $prefs->get('autorating') && $ratingslight_enabled;

	main::DEBUGLOG && $log->is_debug && $log->debug("Marked track as played\n\n");
}

sub markAsSkipped {
	my ($client, $trackURL, $trackURLmd5, $trackMBID) = @_;
	main::INFOLOG && $log->is_info && $log->info('Marking track with url "'.$trackURL.'" as skipped. urlmd5 = '.Data::Dump::dump($trackURLmd5));
	$trackURLmd5 = md5_hex($trackURL) if !$trackURLmd5;

	my $lastSkipped = int(time());
	my $dbh = Slim::Schema->dbh;
	if ($prefs->get('allmusicbrainzidversions')) {
		if ($trackMBID && $trackMBID !~ /^[a-zA-Z0-9\-]+$/) {
			$log->error("Falling back to urlmd5. Invalid MBID format: $trackMBID");
			$trackMBID = '';
		}
		if ($trackMBID) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Updating APC skip count for ALL tracks with MusicBrainz ID = '.Data::Dump::dump($trackMBID));
			eval { $dbh->do("update alternativeplaycount set skipCount = ifnull(skipCount, 0) + 1, lastSkipped = ? where musicbrainz_id = ?", undef, $lastSkipped, $trackMBID) };
			if ($@) { $log->error("Database error: $@"); }
		} else {
			_updateAPCbyUrlmd5OrUrl("set skipCount = ifnull(skipCount, 0) + 1, lastSkipped = ?", $trackURLmd5, $trackURL, $lastSkipped);
		}
	} else {
		_updateAPCbyUrlmd5OrUrl("set skipCount = ifnull(skipCount, 0) + 1, lastSkipped = ?", $trackURLmd5, $trackURL, $lastSkipped);
	}

	_setDynamicPlayedSkippedValue($trackURL, $trackURLmd5, $trackMBID, 2);

	if ($prefs->get('autorating') && $ratingslight_enabled) {
		my $track = Slim::Schema->search('Track', {'urlmd5' => $trackURLmd5 })->first();
		$track = Slim::Schema->objectForUrl({ 'url' => $trackURL }) if !$track;
		_setAutoRatingValue($client, $track, 2);
	}
	main::DEBUGLOG && $log->is_debug && $log->debug("Marked track as skipped\n\n");
}

sub undoLastSkipCountIncrement {
	my ($client, $track) = @_;
	my $undoSkipTimeSpan = $prefs->get('undoskiptimespan');
	if ($undoSkipTimeSpan > 0) {
		my $trackURLmd5 = $track->urlmd5;
		my $trackMBID = getTrackMBID($track) || '';

		my ($skipCount, $lastSkipped);
		my $dbh = Slim::Schema->dbh;
		eval {
			my $sth = $dbh->prepare("select ifnull(alternativeplaycount.skipCount, 0), ifnull(alternativeplaycount.lastSkipped, 0) from alternativeplaycount where alternativeplaycount.urlmd5 = ?");
			$sth->execute($trackURLmd5);
			($skipCount, $lastSkipped) = $sth->fetchrow_array();
			$sth->finish();
			if (!defined($skipCount)) {
				$sth = $dbh->prepare("select ifnull(alternativeplaycount.skipCount, 0), ifnull(alternativeplaycount.lastSkipped, 0) from alternativeplaycount where alternativeplaycount.url = ?");
				$sth->execute($track->url);
				($skipCount, $lastSkipped) = $sth->fetchrow_array();
				$sth->finish();
			}
		};
		if ($@) { $log->error("Database error: $@"); }
		$skipCount //= 0;
		$lastSkipped //= 0;

		my $songDuration = $track->secs;
		my $playedThreshold_percent = ($prefs->get('playedthreshold_percent') || 20) / 100;

		if ($lastSkipped > 0 && (time()-$lastSkipped < ($undoSkipTimeSpan * 60 + $songDuration * $playedThreshold_percent))) {
			main::INFOLOG && $log->is_info && $log->info("Played track was skipped in the last $undoSkipTimeSpan mins. Reducing skip count (by 1) and dynamic played/skipped value (DPSV)");
			my $setClause = ($skipCount - 1 == 0)
				? "set skipCount = null, lastSkipped = null"
				: "set skipCount = skipCount - 1";

			if ($prefs->get('allmusicbrainzidversions')) {
				if ($trackMBID && $trackMBID !~ /^[a-zA-Z0-9\-]+$/) {
					$log->error("Falling back to urlmd5. Invalid MBID format: $trackMBID");
					$trackMBID = '';
				}
				if ($trackMBID) {
					main::DEBUGLOG && $log->is_debug && $log->debug("Reducing skip count (by 1) and dynamic played/skipped value (DPSV) for ALL tracks with MusicBrainz ID = ".Data::Dump::dump($trackMBID));
					eval { $dbh->do("update alternativeplaycount $setClause where musicbrainz_id = ?", undef, $trackMBID) };
					if ($@) { $log->error("Database error: $@"); }
				} else {
					_updateAPCbyUrlmd5OrUrl($setClause, $trackURLmd5, $track->url);
				}
			} else {
				_updateAPCbyUrlmd5OrUrl($setClause, $trackURLmd5, $track->url);
			}

			_setDynamicPlayedSkippedValue($track->url, $trackURLmd5, $trackMBID, 3);
			_setAutoRatingValue($client, $track, 3) if $prefs->get('autorating') && $ratingslight_enabled;
		}
	}
}

sub _reportExternalPlayback {
	my $request = shift;

	if ($request->isNotCommand([['alternativeplaycount'], ['reportplayback']])) {
		$request->setStatusBadDispatch();
		return;
	}
	return if _apiGuard($request, 'reported', 0, 1);

	my $mac = _getRequestParamVal($request, 'mac', 1);
	my $playerName = _getRequestParamVal($request, 'playername', 1);
	my $trackID = _getRequestParamVal($request, 'trackid', 1);
	my $percentPlayed = _getRequestParamVal($request, 'percentplayed', 1);

	$mac = '' unless defined $mac;
	$mac =~ s/^\s+|\s+$//g;
	if (!$mac || length($mac) > 40) {
		$log->warn('reportplayback: missing or invalid mac parameter');
		$request->setStatusBadParams();
		return;
	}

	if (!defined($trackID) || $trackID !~ /^\d+$/) {
		$log->warn('reportplayback: missing or invalid trackid parameter');
		$request->setStatusBadParams();
		return;
	}

	if (!defined($percentPlayed) || $percentPlayed !~ /^\d{1,3}(?:\.\d+)?$/ || $percentPlayed > 100) {
		$log->warn('reportplayback: missing or invalid percentplayed parameter');
		$request->setStatusBadParams();
		return;
	}

	my $track = Slim::Schema->find('Track', $trackID);
	if (!$track) {
		$log->warn("reportplayback: track not found for ID: $trackID");
		$request->setStatusBadParams();
		return;
	}

	if (_isNonTrackRow($track)) {
		$request->setStatusBadParams();
		return;
	}

	$playerName = trimStringLength($playerName, 80) if defined $playerName;
	my $trackURL = $track->url;
	my $trackURLmd5 = $track->urlmd5;
	my $trackMBID = getTrackMBID($track) || '';
	my $dbh = Slim::Schema->dbh;
	my $playedThreshold_percent = $prefs->get('playedthreshold_percent') || 20;

	if ($percentPlayed >= $playedThreshold_percent) {
		main::INFOLOG && $log->is_info && $log->info('External playback report: marking track with url "'.$trackURL.'" as played. urlmd5 = '.Data::Dump::dump($trackURLmd5));

		undoLastSkipCountIncrement(undef, $track);

		my $lastPlayed = int(time());
		if ($prefs->get('playhistory')) {
			Plugins::AlternativePlayCount::Storage->addPlayEntry({
				url => $trackURL,
				urlmd5 => $trackURLmd5,
				musicbrainz_id => $trackMBID,
				played => $lastPlayed,
				rating => _getCurrentRatingValue($track),
				remote => (Slim::Music::Info::isRemoteURL($trackURL) ? 1 : 0),
				client_id => $mac,
			});
			Plugins::AlternativePlayCount::Storage->savePlayer({
				mac => $mac,
				name => $playerName,
				model => undef,
				last_seen => $lastPlayed,
			});
		}

		my $baselineRatingPlayCount;
		if ($prefs->get('autorating') && $prefs->get('baselinerating')) {
			eval {
				my $APCplaycount = $dbh->selectcol_arrayref("select ifnull(alternativeplaycount.playCount, 0) from alternativeplaycount where alternativeplaycount.urlmd5 = ?", undef, $trackURLmd5);
				$baselineRatingPlayCount = $APCplaycount->[0];
				if (!defined($baselineRatingPlayCount)) {
					$APCplaycount = $dbh->selectcol_arrayref("select ifnull(alternativeplaycount.playCount, 0) from alternativeplaycount where alternativeplaycount.url = ?", undef, $trackURL);
					$baselineRatingPlayCount = $APCplaycount->[0];
				}
			};
			if ($@) { $log->error("Database error: $@"); }
		}

		if ($prefs->get('allmusicbrainzidversions')) {
			if ($trackMBID && $trackMBID !~ /^[a-zA-Z0-9\-]+$/) {
				$log->error("Falling back to urlmd5. Invalid MBID format: $trackMBID");
				$trackMBID = '';
			}
			if ($trackMBID) {
				eval { $dbh->do("update alternativeplaycount set playCount = ifnull(playCount, 0) + 1, lastPlayed = ? where musicbrainz_id = ?", undef, $lastPlayed, $trackMBID) };
				if ($@) { $log->error("Database error: $@"); }
			} else {
				_updateAPCbyUrlmd5OrUrl("set playCount = ifnull(playCount, 0) + 1, lastPlayed = ?", $trackURLmd5, $trackURL, $lastPlayed);
			}
		} else {
			_updateAPCbyUrlmd5OrUrl("set playCount = ifnull(playCount, 0) + 1, lastPlayed = ?", $trackURLmd5, $trackURL, $lastPlayed);
		}

		_setDynamicPlayedSkippedValue($trackURL, $trackURLmd5, $trackMBID, 1);
		_setAutoRatingValue(undef, $track, 1, $baselineRatingPlayCount) if $prefs->get('autorating') && $ratingslight_enabled;

	} else {
		main::INFOLOG && $log->is_info && $log->info('External playback report: marking track with url "'.$trackURL.'" as skipped. urlmd5 = '.Data::Dump::dump($trackURLmd5));

		my $lastSkipped = int(time());
		if ($prefs->get('allmusicbrainzidversions')) {
			if ($trackMBID && $trackMBID !~ /^[a-zA-Z0-9\-]+$/) {
				$log->error("Falling back to urlmd5. Invalid MBID format: $trackMBID");
				$trackMBID = '';
			}
			if ($trackMBID) {
				eval { $dbh->do("update alternativeplaycount set skipCount = ifnull(skipCount, 0) + 1, lastSkipped = ? where musicbrainz_id = ?", undef, $lastSkipped, $trackMBID) };
				if ($@) { $log->error("Database error: $@"); }
			} else {
				_updateAPCbyUrlmd5OrUrl("set skipCount = ifnull(skipCount, 0) + 1, lastSkipped = ?", $trackURLmd5, $trackURL, $lastSkipped);
			}
		} else {
			_updateAPCbyUrlmd5OrUrl("set skipCount = ifnull(skipCount, 0) + 1, lastSkipped = ?", $trackURLmd5, $trackURL, $lastSkipped);
		}

		_setDynamicPlayedSkippedValue($trackURL, $trackURLmd5, $trackMBID, 2);
		_setAutoRatingValue(undef, $track, 2) if $prefs->get('autorating') && $ratingslight_enabled;
	}

	$request->addResult('reported', 1);
	$request->setStatusDone();
}

sub _ratingsLightChangedCB {
	my $request = shift;
	return unless $prefs->get('playhistory');

	my $changedURL = $request->getParam('_url');
	my $changedUrlmd5 = $request->getParam('_urlmd5') || (defined $changedURL ? md5_hex($changedURL) : undef);
	my $changedRating = $request->getParam('_ratingpercent');

	return unless defined $changedUrlmd5 && defined $changedRating;

	for my $client (Slim::Player::Client::clients()) {
		next unless defined $client->pluginData('markedAsPlayed') && $client->pluginData('markedAsPlayed') eq $changedUrlmd5;

		main::DEBUGLOG && $log->is_debug && $log->debug('RatingsLight rating changed for already-marked-as-played track on client '.$client->id.' -- updating play_history rating to '.$changedRating);
		Plugins::AlternativePlayCount::Storage->updateLatestPlayRating({
			urlmd5 => $changedUrlmd5,
			client_id => $client->id,
			rating => $changedRating,
		});
	}
}

sub _setDynamicPlayedSkippedValue {
	my ($trackURL, $trackURLmd5, $trackMBID, $action) = @_; # action: 1 = DPSV increase, 2 = DPSV decrease, 3 = undo last DPSV decrease
	return if (!$trackURL || !$trackURLmd5 || !$action);

	# get current DPSV
	my $curDPSV;
	my $dbh = Slim::Schema->dbh;
	eval {
		my $sth = $dbh->prepare("select ifnull(dynPSval, 0) from alternativeplaycount where urlmd5 = ?");
		$sth->execute($trackURLmd5);
		$sth->bind_columns(undef, \$curDPSV);
		$sth->fetch();
		$sth->finish();
		if (!defined($curDPSV)) {
			$sth = $dbh->prepare("select ifnull(dynPSval, 0) from alternativeplaycount where url = ?");
			$sth->execute($trackURL);
			$sth->bind_columns(undef, \$curDPSV);
			$sth->fetch();
			$sth->finish();
		}
	};
	if ($@) { $log->error("Database error: $@"); }
	main::DEBUGLOG && $log->is_debug && $log->debug('Current dynamic played/skipped value (DPSV) = '.Data::Dump::dump($curDPSV));
	return if !defined($curDPSV); # e.g. if rescan invalidated old client playlist

	# calculate new DPSV (range -100 to 100)
	my ($newDPSV, $logActionPrefix);
	my $delta = 100 - abs($curDPSV);
	if ($action == 1 && $curDPSV < 100) {
		$logActionPrefix = 'Increased';
		$delta = $delta/8;
		$delta = 1 if $delta < 1;
		main::DEBUGLOG && $log->is_debug && $log->debug('delta (DPSV increase) = '.$delta);
		$newDPSV = $curDPSV + $delta;
		$newDPSV = roundFloat($newDPSV);
		$newDPSV = 100 if $newDPSV > 100;

	} elsif ($action == 2 && $curDPSV > -100) {
		$logActionPrefix = 'Reduced';
		$delta = $delta/4;
		$delta = 1 if $delta < 1;
		main::DEBUGLOG && $log->is_debug && $log->debug('delta (DPSV decrease) = '.$delta);
		$newDPSV = $curDPSV - $delta;
		$newDPSV = roundFloat($newDPSV);
		$newDPSV = -100 if $newDPSV < -100;

	} elsif ($action == 3 && $curDPSV < 100) {
		$logActionPrefix = 'Reset';
		# Because of rounding, the calculated previous value may differ slightly from the real previous value.
		if ($curDPSV >= 0) {
			$newDPSV = (4 * abs($curDPSV) + 100)/5;
		} elsif ($curDPSV < -25) {
			$newDPSV = (4 * $curDPSV + 100)/3;
		} else {
			$newDPSV = (4 * $curDPSV + 100)/5;
		}
		$newDPSV = roundFloat($newDPSV);
		main::DEBUGLOG && $log->is_debug && $log->debug('Resetting DPSV to previous value = '.$newDPSV);
		$newDPSV = 100 if $newDPSV > 100;
	} else {
		main::DEBUGLOG && $log->is_debug && $log->debug('No action required. # action = '.$action.' -- curRating = '.$curDPSV);
		return;
	}

	# set new DPSV
	if ($prefs->get('allmusicbrainzidversions')) {
		if ($trackMBID && $trackMBID !~ /^[a-zA-Z0-9\-]+$/) {
			$log->error("Falling back to urlmd5. Invalid MBID format: $trackMBID");
			$trackMBID = '';
		}
		if ($trackMBID) {
			main::DEBUGLOG && $log->is_debug && $log->debug("Updating dynamic played/skipped value (DPSV) for ALL tracks with MusicBrainz ID = ".Data::Dump::dump($trackMBID));
			eval { $dbh->do("update alternativeplaycount set dynPSval = ? where musicbrainz_id = ?", undef, $newDPSV, $trackMBID) };
			if ($@) { $log->error("Database error: $@"); }
		} else {
			_updateAPCbyUrlmd5OrUrl("set dynPSval = ?", $trackURLmd5, $trackURL, $newDPSV);
		}
	} else {
		_updateAPCbyUrlmd5OrUrl("set dynPSval = ?", $trackURLmd5, $trackURL, $newDPSV);
	}

	main::INFOLOG && $log->is_info && $log->info($logActionPrefix.' dynamic played/skipped value (DPSV) from '.$curDPSV.' to '.$newDPSV.' for track with url: '.$trackURL);
}

sub _setAutoRatingValue {
	my ($client, $track, $action, $baselineRatingPlayCount) = @_;
	return if (!$track || !$action);

	# can't rate non-library remote tracks
	if ((Slim::Music::Info::isRemoteURL($track->url) == 1) && (!defined($track->extid))) {
		main::DEBUGLOG && $log->is_debug && $log->debug("Can't set rating. Track is remote but not part of LMS library. Track URL: ".$track->url);
		return;
	}

	# get current track rating
	my $curRating = _getCurrentRatingValue($track);
	main::DEBUGLOG && $log->is_debug && $log->debug('Current track rating = '.Data::Dump::dump($curRating));

	# calculate new rating value
	my ($newRating, $logActionPrefix);
	my $delta = $curRating > 50 ? (100 - $curRating) : $curRating;

	# rating actions: 1 = increase, 2 = decrease, 3 = undo last decrease
	if ($action == 1 && $curRating < 100) {
		$logActionPrefix = 'Increasing';
		if ($prefs->get('autorating') == 2) {
			$delta = $prefs->get('autoratinglineardelta');
			main::DEBUGLOG && $log->is_debug && $log->debug('linear rating increase = '.$delta);
		} else {
			# use baseline rating for unplayed and unrated tracks?
			if ($prefs->get('baselinerating') && defined($baselineRatingPlayCount) && $baselineRatingPlayCount == 0 && $curRating == 0) {
				$delta = $prefs->get('baselinerating');
				main::DEBUGLOG && $log->is_debug && $log->debug('applying baseline rating of '.$delta.' to unplayed track');
			} else {
				my $dynAutoRatingFactor = $prefs->get('autoratingdynamicfactor') || 8;
				$delta = $delta/$dynAutoRatingFactor;
				if ($delta < 1) {
					main::DEBUGLOG && $log->is_debug && $log->debug('delta increase raw = '.$delta);
					$delta = 1;
				}
			}
			main::DEBUGLOG && $log->is_debug && $log->debug('rating increase = '.$delta);
		}

		$newRating = $curRating + $delta;
		$newRating = roundFloat($newRating) if $delta > 1;
		$newRating = 100 if $newRating > 100;

	} elsif ($action == 2 && $curRating > 0) {
		$logActionPrefix = 'Reducing';
		if ($prefs->get('autorating') == 2) {
			$delta = $prefs->get('autoratinglineardelta');
			main::DEBUGLOG && $log->is_debug && $log->debug('linear rating decrease = '.$delta);
		} else {
			$delta = $delta/4;
			if ($delta < 1) {
				main::DEBUGLOG && $log->is_debug && $log->debug('delta decrease raw = '.$delta);
				$delta = 1;
			}
			main::DEBUGLOG && $log->is_debug && $log->debug('rating decrease = '.$delta);
		}

		$newRating = $curRating - $delta;
		$newRating = roundFloat($newRating) if $delta > 1;
		$newRating = 0 if $newRating < 0;

	} elsif ($action == 3 && $curRating < 100) {
		$logActionPrefix = 'Resetting';
		if ($prefs->get('autorating') == 2) {
			main::DEBUGLOG && $log->is_debug && $log->debug('linear rating reset increase = '.$prefs->get('autoratinglineardelta'));
			$newRating = $curRating + $prefs->get('autoratinglineardelta');
		# Because of rounding, the calculated previous value may differ from the actual previous value.
		} elsif ($curRating > 50) {
			$newRating = (4 * $curRating + 100)/5;
		} else {
			$newRating = ($curRating * 4)/3;
		}

		$newRating = roundFloat($newRating);
		$newRating = 100 if $newRating > 100;
		$newRating = 0 if $newRating < 0;
	} else {
		main::DEBUGLOG && $log->is_debug && $log->debug('No action required. # action = '.$action.' -- curRating = '.$curRating);
		return;
	}

	# set new rating
	main::INFOLOG && $log->is_info && $log->info($logActionPrefix.' rating value from '.$curRating.' to '.$newRating.' for track with url: '.$track->url."\n\n");

	my $ratingslightCommand = $client ? 'setratingpercent' : 'setratingpercentnoclient';
	Slim::Control::Request::executeRequest($client, ['ratingslight', $ratingslightCommand, 'track_id:'.$track->id, $newRating]);
}

sub _skipWithoutCount {
	my $request = shift;
	my $client = $request->client();

	if (!$request->isQuery([['alternativeplaycount'],['skipwithoutcount']])) {
		$log->warn('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}
	if (!defined $client) {
		$log->warn('client required!');
		$request->setStatusNeedsClient();
		return;
	}
	my $trackID = _getRequestParamVal($request, 'trackid', 1);
	if (!$trackID) {
		$log->warn('track ID required!');
		$request->setStatusBadParams();
		return;
	}

	my $track = Slim::Schema->find('Track', $trackID);
	if (!$track) {
		$log->warn("Track not found for ID: $trackID");
		$request->setStatusBadParams();
		return;
	}
	$client->pluginData('skipWithoutCountTrackURLmd5' => $track->urlmd5);
	$request->addResult('track_id', $track->id + 0);
	$request->addResult('is_current_track', (($client->pluginData('currentTrackURLmd5') // '') eq ($track->urlmd5 // '')) ? 1 : 0);

	Slim::Control::Request::executeRequest($client, ['playlist', 'index', '+1']);

	$request->setStatusDone();
}


## backup, restore

sub backupScheduler {
	main::DEBUGLOG && $log->is_debug && $log->debug('Checking backup scheduler');
	main::DEBUGLOG && $log->is_debug && $log->debug('Killing all backup timers');
	Slim::Utils::Timers::killTimers(undef, \&backupScheduler);

	if ($prefs->get('scheduledbackups')) {
		if (Slim::Music::Import->stillScanning) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Library scan in progress. Postponing scheduled backup check.');
			Slim::Utils::Timers::setTimer(undef, time() + 60, \&backupScheduler);
			return;
		}

		my $backuptime = $prefs->get('backuptime');
		my $day = $prefs->get('backup_lastday');
		if (!defined($day)) {
			$day = '';
		}
		main::DEBUGLOG && $log->is_debug && $log->debug('backup time = '.Data::Dump::dump($backuptime));
		main::DEBUGLOG && $log->is_debug && $log->debug('last backup day = '.Data::Dump::dump($day));

		if (defined($backuptime) && $backuptime ne '') {
			my $time = 0;
			$backuptime =~ s{
				^(0?[0-9]|1[0-9]|2[0-3]):([0-5][0-9])$
			}{
				$time = ($1 * 60 * 60) + ($2 * 60);
			}iegsx;
			my ($sec,$min,$hour,$mday,$mon,$year) = localtime(time);
			main::DEBUGLOG && $log->is_debug && $log->debug('local time = '.Data::Dump::dump(padnum($hour).':'.padnum($min).':'.padnum($sec).' -- '.padnum($mday).'.'.padnum($mon).'.'));

			my $currenttime = $hour * 60 * 60 + $min * 60;

			if (($day ne $mday) && $currenttime > $time) {
				main::DEBUGLOG && $log->is_debug && $log->debug('Starting scheduled backup');
				eval {
					createBackup();
				};
				if ($@) {
					$log->error("Scheduled backup failed: $@");
				}
				$prefs->set('backup_lastday',$mday);
			} else {
				my $timeleft = $time - $currenttime;
				if ($day eq $mday) {
					$timeleft = $timeleft + 60 * 60 * 24;
				}
				main::DEBUGLOG && $log->is_debug && $log->debug(parse_duration($timeleft)." ($timeleft seconds) left until next scheduled backup time. The actual backup is created no later than 30 minutes after the set backup time.");
			}

			Slim::Utils::Timers::setTimer(undef, time() + 1800, \&backupScheduler);
		}
	}
}

sub restoreFromBackup {
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Access to APC table blocked until library scan is completed');
		return;
	}

	my $clearallbeforerestore = $prefs->get('clearallbeforerestore');

	if ($prefs->get('status_backuprestore')) {
		$log->warn('A restore is already in progress, please wait for it to finish');
		return;
	}

	$prefs->set('status_backuprestore', 2);
	$prefs->set('backuprestoreprogresspercentage', 0);
	$prefs->set('backuprestoreresult', 0);
	if ($backupFH) {
		close($backupFH);
		$backupFH = undef;
	}
	$opened = 0;
	$backupParserNB = undef;
	$backupParser = undef;
	if ($extRestoreFH) {
		close($extRestoreFH);
		$extRestoreFH = undef;
	}
	$extOpened = 0;
	$extRestoreParserNB = undef;
	$extRestoreParser = undef;
	$restoreCount = 0;
	$restoreErrors = 0;
	$restoreCombinedItemsDone = 0;
	$extPlayHistoryRestoredCount = 0;
	$extPlayerRestoredCount = 0;
	$extRestoreErrors = 0;
	$extSkippedCount = 0;
	$extBackupSourceOS = undef;
	$unidentifiableCount = 0;
	$unmatchedCount = 0;
	@unmatchedTrackURLs = ();
	$restorestarted = time();
	my $restorefile = $prefs->get('restorefile');
	my $restoreexternalfile = $prefs->get('restoreexternalfile');

	if ($restoreexternalfile && !$prefs->get('playhistory')) {
		main::INFOLOG && $log->is_info && $log->info('Play history is disabled. Ignoring external data backup file.');
		$restoreexternalfile = '';
	}

	if ($restorefile || $restoreexternalfile) {
		$restoreTotalCount = $restorefile ? _getAPCBackupTrackCount($restorefile) : 0;
		($backupSourceOS, $backupSourceCodepage) = $restorefile ? _getAPCBackupSourceInfo($restorefile) : (undef, undef);
		my $currentOSDetails = Slim::Utils::OSDetect::details();
		$preferCodepageFirst = (defined $backupSourceOS && $backupSourceOS eq 'Windows' && ($currentOSDetails->{'os'} || '') ne 'Windows') ? 1 : 0;
		($extPlayHistoryTotalCount, $extPlayerTotalCount) = $restoreexternalfile ? _getExternalBackupCount($restoreexternalfile) : (0, 0);
		$extRestoreTotalCount = $extPlayHistoryTotalCount + $extPlayerTotalCount;
		$restoreCombinedTotal = $restoreTotalCount + $extRestoreTotalCount;

		if ($restorefile) {
			if ($clearallbeforerestore) {
				resetAPCDatabase(1);
			}
			main::INFOLOG && $log->is_info && $log->info('Starting restore from backup file');
			initRestore();
			Slim::Utils::Scheduler::add_task(\&restoreScanFunction);
		} else {
			_finishOrStartExternalRestore();
		}
	} else {
		$log->error('Error: No backup file specified');
		$prefs->set('backuprestoreresult', 4);
		$prefs->set('status_backuprestore', 0);
	}
}

sub _getAPCBackupSourceInfo {
	my $xmlFile = shift;
	my ($sourceOS, $sourceCodepage);

	open(my $fh, '<', $xmlFile) or do {
		$log->warn("Could not open backup file to detect its source OS: $xmlFile ($!)");
		return (undef, undef);
	};
	for (1..15) {
		my $line = <$fh>;
		last unless defined $line;
		if ($line =~ /<backupos>(.*?)<\/backupos>/) {
			$sourceOS = $1 || undef;
		}
		if ($line =~ /<backupcodepage>(.*?)<\/backupcodepage>/) {
			$sourceCodepage = $1 || undef;
		}
		last if defined $sourceOS && defined $sourceCodepage;
	}
	close($fh);

	main::INFOLOG && $log->is_info && $log->info('Backup source OS: '.($sourceOS || 'unknown (pre-dates this field)').', codepage: '.($sourceCodepage || 'n/a'));

	return ($sourceOS, $sourceCodepage);
}

sub _getAPCBackupTrackCount {
	my $xmlFile = shift;
	my $count;

	open(my $fh, '<', $xmlFile) or return 0;
	for (1..15) {
		my $line = <$fh>;
		last unless defined $line;
		if ($line =~ /<trackcount>(\d+)<\/trackcount>/) {
			$count = $1;
			last;
		}
	}
	close($fh);

	if (!defined $count) {
		main::DEBUGLOG && $log->is_debug && $log->debug('No trackcount element found in backup file - falling back to counting <track> occurrences (older backup format)');
		open(my $fh2, '<', $xmlFile) or return 0;
		$count = 0;
		while (my $line = <$fh2>) {
			my $matches = () = $line =~ /<track>/g;
			$count += $matches;
		}
		close($fh2);
	}

	return $count || 0;
}

sub _getExternalBackupCount {
	my $xmlFile = shift;
	my ($playHistoryCount, $playerCount);

	open(my $fh, '<', $xmlFile) or return (0, 0);
	for (1..15) {
		my $line = <$fh>;
		last unless defined $line;
		if ($line =~ /<playhistorycount>(\d+)<\/playhistorycount>/) {
			$playHistoryCount = $1;
		}
		if ($line =~ /<playercount>(\d+)<\/playercount>/) {
			$playerCount = $1;
		}
		last if defined $playHistoryCount && defined $playerCount;
	}
	close($fh);

	if (!defined $playHistoryCount || !defined $playerCount) {
		main::DEBUGLOG && $log->is_debug && $log->debug('playhistorycount/playercount element not found in external backup file - falling back to counting <entry>/<player> occurrences');
		open(my $fh2, '<', $xmlFile) or return (0, 0);
		$playHistoryCount = 0;
		$playerCount = 0;
		while (my $line = <$fh2>) {
			my $entryMatches = () = $line =~ /<entry>/g;
			my $playerMatches = () = $line =~ /<player>/g;
			$playHistoryCount += $entryMatches;
			$playerCount += $playerMatches;
		}
		close($fh2);
	}

	return (($playHistoryCount || 0), ($playerCount || 0));
}

sub initRestore {
	if (defined($backupParserNB)) {
		eval {$backupParserNB->parse_done};
		$backupParserNB = undef;
	}
	$backupParser = XML::Parser->new(
		'ErrorContext' => 2,
		'ProtocolEncoding' => 'UTF-8',
		'NoExpand' => 1,
		'NoLWP' => 1,
		'Handlers' => {
			'Start' => \&handleStartElement,
			'Char' => \&handleCharElement,
			'End' => \&handleEndElement,
		},
	);
}

sub restoreScanFunction {
	my $restorefile = $prefs->get('restorefile');
	if ($opened != 1) {
		open($backupFH, '<', $restorefile) || do {
			$log->error('Couldn\'t open backup file: '.$restorefile);
			$prefs->set('backuprestoreresult', 4);
			$prefs->set('status_backuprestore', 0);
			return 0;
		};
		$opened = 1;
		$inTrack = 0;
		$inValue = 0;
		$restoreDone = 0;
		%restoreitem = ();
		$currentKey = undef;

		if (defined $backupParser) {
			$backupParserNB = $backupParser->parse_start();
		} else {
			$log->warn('No backupParser was defined!');
		}
	}

	if (defined $backupParserNB) {
		my ($line, $reachedEOF);
		{
			local $/ = '>';
			for (my $i = 0; $i < 25;) {
				my $singleLine = <$backupFH>;
				if (defined($singleLine)) {
					$line .= $singleLine;
					if ($singleLine =~ /(<\/track>)$/) {
						$i++;
					}
				} else {
					last;
				}
			}
			$reachedEOF = eof($backupFH);
		}
		$line //= '';
		$line =~ s/&#(\d*);/escape(chr($1))/ge;
		eval { $backupParserNB->parse_more($line) };
		if ($@) {
			$log->error("Error parsing backup file: $@");
			$restoreErrors++;
			doneScanning();
			return 0;
		}
		if ($restoreDone) {
			doneScanning();
			return 0;
		}
		if ($reachedEOF) {
			$log->error('Backup file ended unexpectedly before the closing </AlternativePlayCount> tag was found - the file may be incomplete, corrupted, or not a valid APC backup file.');
			$restoreErrors++;
			doneScanning();
			return 0;
		}
		return 1;
	}

	$log->warn('No backupParserNB defined!');
	$prefs->set('backuprestoreresult', 4);
	$prefs->set('status_backuprestore', 0);
	return 0;
}

sub doneScanning {
	if (defined $backupParserNB) {
		eval {$backupParserNB->parse_done};
	}

	$backupParserNB = undef;
	$backupParser = undef;
	$opened = 0;
	close $backupFH;
	$backupFH = undef;

	main::INFOLOG && $log->is_info && $log->info('APC table restore completed after '.(time() - $restorestarted).' seconds. Restored '.$restoreCount.($restoreCount == 1 ? ' track.' : ' tracks.'));
	if ($unidentifiableCount || $unmatchedCount) {
		if (!$restoreCount) {
			$log->error("APC table restore matched 0 of $restoreTotalCount track(s) in the backup to a track in the alternativeplaycount table - nothing was restored.");
		}
		if ($unidentifiableCount) {
			$log->error("APC table restore: $unidentifiableCount of $restoreTotalCount track(s) had no usable identifier (no urlmd5, url or musicbrainz id) in the backup entry itself and were skipped - this usually indicates a corrupted or unusually old backup file. Enable INFO level logging before the next restore for a per-track list.");
		}
		if ($unmatchedCount) {
			writeUnmatchedTracksToFile();
			my $unmatchedMsg = "APC table restore: $unmatchedCount of $restoreTotalCount track(s) had a valid identifier in the backup but no matching track was found in the alternativeplaycount table and those values were skipped - this can happen if those tracks were since deleted, moved or renamed. See APC_Restore-Unmatched-Tracks.txt in the AlternativePlayCount folder for the full list.";
			my $currentOS = Slim::Utils::OSDetect::details()->{'os'} || '';
			if (defined $backupSourceOS && $backupSourceOS ne $currentOS) {
				$unmatchedMsg .= " This backup was created on a different operating system ($backupSourceOS) than this server is currently running on ($currentOS), which can prevent some tracks from being matched.";
				if ($currentOS eq 'Windows') {
					$unmatchedMsg .= " Windows in particular forbids several characters in file and folder names (< > : \" | ? *) that are valid on $backupSourceOS - tracks using these characters cannot exist under their original name on this system and will remain unmatched.";
				}
			}
			$log->error($unmatchedMsg);
		}
	}
	@unmatchedTrackURLs = ();

	_finishOrStartExternalRestore();
}

sub handleStartElement {
	my ($p, $element) = @_;

	if ($inTrack) {
		$currentKey = $element;
		$inValue = 1;
		$restoreitem{$currentKey} = '';
	}
	if ($element eq 'track') {
		$inTrack = 1;
	}
	if ($element eq 'TrackStat') {
		$prefs->set('isTSlegacyBackupFile', 1);
		main::DEBUGLOG && $log->is_debug && $log->debug('Is TS legacy backup file');
	}
}

sub handleCharElement {
	my ($p, $value) = @_;

	if ($inValue && $currentKey) {
		$restoreitem{$currentKey} .= $value;
	}
}

sub handleEndElement {
	my ($p, $element) = @_;
	$inValue = 0;
	my $isTSlegacyBackupFile = $prefs->get('isTSlegacyBackupFile');

	if ($inTrack && $element eq 'track') {
		$inTrack = 0;

		my $curTrack = \%restoreitem;
		my $fullTrackURLraw = $curTrack->{'url'};
		my $backupTrackURLmd5 = $isTSlegacyBackupFile ? undef : $curTrack->{'urlmd5'};
		my $isRemote = $isTSlegacyBackupFile ? undef : $curTrack->{'remote'};
		my $relTrackURLraw = $isTSlegacyBackupFile ? undef : $curTrack->{'relurl'};
		my $trackMBID = $isTSlegacyBackupFile ? $curTrack->{'musicbrainzId'} : $curTrack->{'musicbrainzid'};

		my $fullTrackURL = Encode::decode('utf8', unescape($fullTrackURLraw));

		# encode_locale() matches whatever byte encoding this LMS instance itself used when it scanned
		# local files (UTF-8 on Linux/macOS, the active ANSI codepage on Windows) - falls back to plain UTF-8 encoding on LMS versions that lack this function
		my $encodeForLocalPath = Slim::Utils::Unicode->can('encode_locale') ? \&Slim::Utils::Unicode::encode_locale : sub { return Encode::encode('utf8', $_[0]); };

		# a Windows source backup names its own codepage; without that field, still try the common
		# Western default unless the source is positively known to be non-Windows (Darwin/Linux)
		my $sourceCodepage = $backupSourceCodepage || ((!defined $backupSourceOS || $backupSourceOS eq 'Windows') ? 'cp1252' : undef);

		# builds NFC and NFD variants from already-decoded text, re-encoded for this machine's locale.
		# $isFullURL also runs the result back through fileURLFromPath/pathFromFileURL for full URLs
		my $buildNfcNfdVariants = sub {
			my ($decodedText, $isFullURL) = @_;
			return (undef, undef) unless defined $decodedText;
			my $nfc = $encodeForLocalPath->(Unicode::Normalize::NFC($decodedText));
			my $nfd = $encodeForLocalPath->(Unicode::Normalize::NFD($decodedText));
			if ($isFullURL && Slim::Music::Info::isFileURL($nfc)) {
				$nfc = Slim::Utils::Misc::fileURLFromPath(Slim::Utils::Misc::pathFromFileURL($nfc));
				$nfd = Slim::Utils::Misc::fileURLFromPath(Slim::Utils::Misc::pathFromFileURL($nfd));
			}
			return ($nfc, $nfd);
		};

		my ($fullTrackURLnfc, $fullTrackURLnfd, $fullTrackURLcpNfc, $fullTrackURLcpNfd);
		if ($fullTrackURLraw) {
			my $fullTrackURLrawBytes = unescape(unescape($fullTrackURLraw));

			($fullTrackURLnfc, $fullTrackURLnfd) = $buildNfcNfdVariants->(Encode::decode('utf8', $fullTrackURLrawBytes), 1);

			# a Windows source may have written its own file:// URL using the active ANSI codepage instead of UTF-8 (e.g. a single 0xE3 byte for one accented character)
			# decode with that codepage instead of UTF-8, then build the same NFC/NFD variants as above
			if ($sourceCodepage) {
				my $fullTrackURLcpDecoded = eval { Encode::decode($sourceCodepage, $fullTrackURLrawBytes) };
				main::DEBUGLOG && $log->is_debug && $log->debug("Could not decode full track URL as $sourceCodepage: $@") if $@;
				($fullTrackURLcpNfc, $fullTrackURLcpNfd) = $buildNfcNfdVariants->($fullTrackURLcpDecoded, 1) if defined $fullTrackURLcpDecoded;
			}
		}

		my ($relTrackURL, $relTrackURLnfc, $relTrackURLnfd, $relTrackURLcpNfc, $relTrackURLcpNfd);
		if ($relTrackURLraw) {
			$relTrackURL = Encode::decode('utf8', unescape($relTrackURLraw));
			$relTrackURL =~ s/^\.\///;

			# second unescape pass fully resolves double-encoded backup entries down to raw bytes
			# NFC/NFD-normalizes to cover both migration directions (macOS decomposes, most other filesystems compose)
			# re-encoded for this machine's locale for a consistent fileURLFromPath() call
			my $relTrackURLrawBytes = unescape(unescape($relTrackURLraw));
			my $relTrackURLdecoded = Encode::decode('utf8', $relTrackURLrawBytes);
			$relTrackURLdecoded =~ s/^\.\///;

			($relTrackURLnfc, $relTrackURLnfd) = $buildNfcNfdVariants->($relTrackURLdecoded, 0);

			# same Windows-codepage fallback as above, applied to the relative path
			if ($sourceCodepage) {
				my $relTrackURLcpDecoded = eval { Encode::decode($sourceCodepage, $relTrackURLrawBytes) };
				main::DEBUGLOG && $log->is_debug && $log->debug("Could not decode relative track URL as $sourceCodepage: $@") if $@;
				if (defined $relTrackURLcpDecoded) {
					$relTrackURLcpDecoded =~ s/^\.\///;
					($relTrackURLcpNfc, $relTrackURLcpNfd) = $buildNfcNfdVariants->($relTrackURLcpDecoded, 0);
				}
			}
		}

		# build every plausible current URL for this track (the full backup URL + one reconstruction per configured media folder for local tracks) and check them against the APC table
		my @candidateURLs;
		my %seenFullURL;
		for my $candidate ($preferCodepageFirst ? ($fullTrackURLcpNfc, $fullTrackURLcpNfd, $fullTrackURL, $fullTrackURLnfc, $fullTrackURLnfd) : ($fullTrackURL, $fullTrackURLnfc, $fullTrackURLnfd, $fullTrackURLcpNfc, $fullTrackURLcpNfd)) {
			next unless $candidate;
			next if $seenFullURL{$candidate}++;
			push @candidateURLs, $candidate;
		}

		if (!($isRemote && $isRemote == 1) && $relTrackURL) {
			my $lmsmusicdirs = getMusicDirs();
			my $dirSep = File::Spec->canonpath("/");
			my %seenRawRelPath;
			my @rawRelPathVariants;
			for my $relPath ($preferCodepageFirst ? ($relTrackURLcpNfc, $relTrackURLcpNfd, $relTrackURLnfc, $relTrackURLnfd) : ($relTrackURLnfc, $relTrackURLnfd, $relTrackURLcpNfc, $relTrackURLcpNfd)) {
				next unless $relPath;
				next if $seenRawRelPath{$relPath}++;
				push @rawRelPathVariants, $relPath;
			}
			foreach my $mediaDir (@{$lmsmusicdirs}) {
				if ($preferCodepageFirst) {
					push @candidateURLs, map { Slim::Utils::Misc::fileURLFromPath($mediaDir.$dirSep.$_) } @rawRelPathVariants;
					push @candidateURLs, Slim::Utils::Misc::fileURLFromPath($mediaDir.$dirSep).$relTrackURL;
				} else {
					push @candidateURLs, Slim::Utils::Misc::fileURLFromPath($mediaDir.$dirSep).$relTrackURL;
					push @candidateURLs, map { Slim::Utils::Misc::fileURLFromPath($mediaDir.$dirSep.$_) } @rawRelPathVariants;
				}
			}
		}
		main::DEBUGLOG && $log->is_debug && $log->debug('Candidate URLs for this track: '.Data::Dump::dump(\@candidateURLs));

		my @urlmd5Candidates;
		push @urlmd5Candidates, $backupTrackURLmd5 if $backupTrackURLmd5;
		for my $candidateURL (@candidateURLs) {
			my $freshUrlmd5 = md5_hex($candidateURL);
			push @urlmd5Candidates, $freshUrlmd5 unless grep { $_ eq $freshUrlmd5 } @urlmd5Candidates;
			if (Slim::Utils::Misc->can('safe_md5_hex')) {
				my $freshSafeUrlmd5 = Slim::Utils::Misc::safe_md5_hex($candidateURL);
				push @urlmd5Candidates, $freshSafeUrlmd5 unless grep { $_ eq $freshSafeUrlmd5 } @urlmd5Candidates;
			}
		}

		if (!@urlmd5Candidates && !$trackMBID) {
			$unidentifiableCount++;
			$log->error("No valid urlmd5, url or musicbrainz id for this track - can't restore values. fullTrackURLraw=".Data::Dump::dump($fullTrackURLraw)." ## relTrackURLraw=".Data::Dump::dump($relTrackURLraw)." ## backupTrackURLmd5=".Data::Dump::dump($backupTrackURLmd5)." ## trackMBID=".Data::Dump::dump($trackMBID)." ## candidateURLs count=".scalar(@candidateURLs));
		} else {
			my $dbh = Slim::Schema->dbh;
			my (@bindVals, $setClause);

			if ($isTSlegacyBackupFile) {
				my $playCount = (!defined($curTrack->{'playCount'}) || $curTrack->{'playCount'} !~ /^\d+$/) ? undef : $curTrack->{'playCount'} + 0;
				my $lastPlayed = toIntTimestamp($curTrack->{'lastPlayed'});
				$setClause = "set playCount = ?, lastPlayed = ?";
				@bindVals = ($playCount, $lastPlayed);
				main::DEBUGLOG && $log->is_debug && $log->debug("Setting these values for track: playCount = ".($playCount // 'NULL').", lastPlayed = ".($lastPlayed // 'NULL')."\n");
			} else {
				my $playCount = (!defined($curTrack->{'playcount'}) || $curTrack->{'playcount'} !~ /^\d+$/) ? undef : $curTrack->{'playcount'} + 0;
				my $lastPlayed = toIntTimestamp($curTrack->{'lastplayed'});
				my $skipCount = (!defined($curTrack->{'skipcount'}) || $curTrack->{'skipcount'} !~ /^\d+$/) ? undef : $curTrack->{'skipcount'} + 0;
				my $lastSkipped = toIntTimestamp($curTrack->{'lastskipped'});
				my $dynPSval = (!defined($curTrack->{'dynpsval'}) || $curTrack->{'dynpsval'} eq '' || $curTrack->{'dynpsval'} !~ /^-?\d+$/) ? undef : $curTrack->{'dynpsval'} + 0;
				if (defined($playCount) && $playCount == 0) {
					$playCount = undef;
					$lastPlayed = undef;
				}
				if (defined($skipCount) && $skipCount == 0) {
					$skipCount = undef;
					$lastSkipped = undef;
				}
				$setClause = "set playCount = ?, lastPlayed = ?, skipCount = ?, lastSkipped = ?, dynPSval = ?";
				@bindVals = ($playCount, $lastPlayed, $skipCount, $lastSkipped, $dynPSval);
				main::DEBUGLOG && $log->is_debug && $log->debug("Setting these values for track: playCount = ".($playCount // 'NULL').", lastPlayed = ".($lastPlayed // 'NULL').", skipCount = ".($skipCount // 'NULL').", lastSkipped = ".($lastSkipped // 'NULL').", dynPSval = ".($dynPSval // 'NULL')."\n");
			}

			my $updated = 0;
			for my $urlmd5Candidate (@urlmd5Candidates) {
				if ($urlmd5Candidate !~ /^[a-f0-9]{32}$/i) {
					$log->error("Invalid urlmd5 in backup file, skipping candidate: $urlmd5Candidate");
					next;
				}
				my $rowsAffected = eval { $dbh->do("update alternativeplaycount $setClause where urlmd5 = ?", undef, @bindVals, $urlmd5Candidate) };
				if ($@) {
					$log->error("Database error: $@");
					next;
				}
				if ($rowsAffected && $rowsAffected > 0) {
					$updated = 1;
					$restoreCount++;
					last;
				}
			}

			if (!$updated && $trackMBID) {
				if ($trackMBID !~ /^[a-zA-Z0-9\-]+$/) {
					$log->error("Invalid MBID in backup file, skipping track: $trackMBID");
				} else {
					main::DEBUGLOG && $log->is_debug && $log->debug("** Trying to restore values for track with musicbrainz ID = ".$trackMBID);
					my $rowsAffected = eval { $dbh->do("update alternativeplaycount $setClause where musicbrainz_id = ?", undef, @bindVals, $trackMBID) };
					if ($@) { $log->error("Database error: $@"); }
					elsif ($rowsAffected && $rowsAffected > 0) { $updated = 1; $restoreCount++; }
				}
			}

			unless ($updated) {
				$unmatchedCount++;
				push @unmatchedTrackURLs, $fullTrackURL || '(no URL in backup entry)';
				main::DEBUGLOG && $log->is_debug && $log->debug("Could not find a matching track in alternativeplaycount table for this track - tried urlmd5 candidates: ".Data::Dump::dump(\@urlmd5Candidates)." ## musicbrainz id: ".Data::Dump::dump($trackMBID)." ## backup URL was: ".Data::Dump::dump($fullTrackURL));
			}
		}

		$restoreCombinedItemsDone++;
		if ($restoreCombinedTotal) {
			$prefs->set('backuprestoreprogresspercentage', sprintf("%.0f", ($restoreCombinedItemsDone / $restoreCombinedTotal) * 100));
		}
		%restoreitem = ();
	}
	if ($element eq 'AlternativePlayCount' || $element eq 'TrackStat') {
		$restoreDone = 1;
	}
}

sub writeUnmatchedTracksToFile {
	my $filename = catfile($prefs->get('apcfolderpath'), 'APC_Restore-Unmatched-Tracks.txt');
	my $output = FileHandle->new($filename, '>:utf8') or do {
		$log->error('Could not open '.$filename.' for writing. Does the AlternativePlayCount folder exist? Does LMS have read/write permissions (755) for the (parent) folder?');
		return;
	};
	print $output strftime("%Y-%m-%d -- %H:%M:%S", localtime time)."\n";
	print $output scalar(@unmatchedTrackURLs)." track(s) could not be matched during the last restore:\n\n";
	print $output $_."\n" foreach @unmatchedTrackURLs;
	close $output;
}

sub _finalizeRestore {
	my $totalCount = $restoreCount + $extPlayHistoryRestoredCount + $extPlayerRestoredCount;
	my $totalHardErrors = $restoreErrors + $extRestoreErrors;
	my $mainSkipped = $unidentifiableCount + $unmatchedCount;
	my $historySkipped = $extSkippedCount;
	my $totalSkipped = $mainSkipped + $historySkipped;
	my $elapsedSeconds = time() - $restorestarted;
	my $itemsWord = $totalCount == 1 ? 'item' : 'items';
	my $wikiURL = 'https://github.com/AF-1/sobras/wiki/Restoring-backups-across-operating-systems';

	my @summaryParts;
	push @summaryParts, "$restoreCount of $restoreTotalCount APC track(s)" if $restoreTotalCount;
	push @summaryParts, "$extPlayHistoryRestoredCount of $extPlayHistoryTotalCount history item(s)" if $extPlayHistoryTotalCount;
	push @summaryParts, "$extPlayerRestoredCount of $extPlayerTotalCount player(s)" if $extPlayerTotalCount;
	my $summary = @summaryParts ? ': '.join(', ', @summaryParts) : '';

	if ($totalHardErrors) {
		my $errorMsg = "Restore completed after $elapsedSeconds seconds with errors. Restored $totalCount $itemsWord$summary, $totalHardErrors item(s) failed to import due to a parsing or database error";
		$errorMsg .= " and $totalSkipped item(s) were skipped (unmatched, unidentifiable, or from an incompatible source)" if $totalSkipped;
		$errorMsg .= " - check the server log for details. More info: $wikiURL\n\n";
		$log->error($errorMsg);
	} elsif ($totalSkipped) {
		if ($mainSkipped && $historySkipped) {
			$log->error("Restore completed after $elapsedSeconds seconds. Restored $totalCount $itemsWord$summary, with $mainSkipped of $restoreTotalCount track(s) skipped (unmatched or unidentifiable) and $historySkipped of $extPlayHistoryTotalCount history item(s) skipped. More info: $wikiURL\n\n");
		} elsif ($historySkipped) {
			$log->error("Restore completed after $elapsedSeconds seconds. Restored $totalCount $itemsWord$summary, with $historySkipped of $extPlayHistoryTotalCount history item(s) skipped. More info: $wikiURL\n\n");
		} else {
			$log->error("Restore completed after $elapsedSeconds seconds. Restored $totalCount $itemsWord$summary, with $mainSkipped of $restoreTotalCount track(s) skipped (unmatched or unidentifiable). More info: $wikiURL\n\n");
		}
	} else {
		main::INFOLOG && $log->is_info && $log->info("Restore completed after $elapsedSeconds seconds. Restored $totalCount $itemsWord$summary.\n\n");
	}

	$prefs->set('isTSlegacyBackupFile', 0);
	$prefs->set('backuprestoreprogresspercentage', 100);
	$prefs->set('backuprestoreresult', ($totalHardErrors > 0 || ($totalSkipped && !$totalCount)) ? 4 : ($totalSkipped ? 5 : 3));
	$prefs->set('restorefile', '');
	$prefs->set('restoreexternalfile', '');
	$prefs->set('status_backuprestore', 0);
}

sub _finishOrStartExternalRestore {
	if ($prefs->get('restoreexternalfile') && $extRestoreTotalCount) {
		_startExternalRestore();
	} else {
		_finalizeRestore();
	}
}

sub _startExternalRestore {
	$extSkippedCount = 0;
	my $restoreexternalfile = $prefs->get('restoreexternalfile');
	($extBackupSourceOS) = $restoreexternalfile ? _getAPCBackupSourceInfo($restoreexternalfile) : (undef);

	if (defined($extRestoreParserNB)) {
		eval {$extRestoreParserNB->parse_done};
		$extRestoreParserNB = undef;
	}
	$extRestoreParser = XML::Parser->new(
		'ErrorContext' => 2,
		'ProtocolEncoding' => 'UTF-8',
		'NoExpand' => 1,
		'NoLWP' => 1,
		'Handlers' => {
			'Start' => \&handleExternalStartElement,
			'Char' => \&handleExternalCharElement,
			'End' => \&handleExternalEndElement,
		},
	);
	Slim::Utils::Scheduler::add_task(\&externalRestoreScanFunction);
}

sub externalRestoreScanFunction {
	my $restoreexternalfile = $prefs->get('restoreexternalfile');
	if ($extOpened != 1) {
		open($extRestoreFH, '<', $restoreexternalfile) || do {
			$log->error('Couldn\'t open external data backup file: '.$restoreexternalfile);
			$prefs->set('backuprestoreresult', 4);
			$prefs->set('status_backuprestore', 0);
			return 0;
		};
		$extOpened = 1;
		$extInEntry = 0;
		$extInPlayer = 0;
		$extInValue = 0;
		$extRestoreDone = 0;
		%extRestoreItem = ();
		$extCurrentKey = undef;
		require Plugins::AlternativePlayCount::Storage;
		Plugins::AlternativePlayCount::Storage->clearPlayHistory();

		if (defined $extRestoreParser) {
			$extRestoreParserNB = $extRestoreParser->parse_start();
		} else {
			$log->warn('No external restore parser was defined!');
		}
	}

	if (defined $extRestoreParserNB) {
		my ($line, $reachedEOF);
		{
			local $/ = '>';
			for (my $i = 0; $i < 25;) {
				my $singleLine = <$extRestoreFH>;
				if (defined($singleLine)) {
					$line .= $singleLine;
					if ($singleLine =~ /(<\/entry>|<\/player>)$/) {
						$i++;
					}
				} else {
					last;
				}
			}
			$reachedEOF = eof($extRestoreFH);
		}
		$line //= '';
		$line =~ s/&#(\d*);/escape(chr($1))/ge;
		eval { $extRestoreParserNB->parse_more($line) };
		if ($@) {
			$log->error("Error parsing external data backup file: $@");
			$extRestoreErrors++;
			_doneExternalScanning();
			return 0;
		}
		if ($extRestoreDone) {
			_doneExternalScanning();
			return 0;
		}
		if ($reachedEOF) {
			$log->error('External data backup file ended unexpectedly before the closing </APCExternalData> tag was found - the file may be incomplete, corrupted, or not a valid APC external data backup file.');
			$extRestoreErrors++;
			_doneExternalScanning();
			return 0;
		}
		return 1;
	}

	$log->warn('No external restore parser (NB) defined!');
	$prefs->set('backuprestoreresult', 4);
	$prefs->set('status_backuprestore', 0);
	return 0;
}

sub _doneExternalScanning {
	if (defined $extRestoreParserNB) {
		eval {$extRestoreParserNB->parse_done};
	}

	$extRestoreParserNB = undef;
	$extRestoreParser = undef;
	$extOpened = 0;
	close $extRestoreFH;
	$extRestoreFH = undef;

	require Plugins::AlternativePlayCount::Storage;
	Plugins::AlternativePlayCount::Storage->trimPlayHistory();

	main::INFOLOG && $log->is_info && $log->info("External data restore completed. Restored $extPlayHistoryRestoredCount of $extPlayHistoryTotalCount history item(s) and $extPlayerRestoredCount of $extPlayerTotalCount player(s).");
	if ($extSkippedCount) {
		$log->error("External data restore: $extSkippedCount local play history item(s) were skipped because this backup's origin (".($extBackupSourceOS || 'unknown, older or corrupted backup file').") does not match this server's operating system - their file paths cannot be resolved here. Remote entries that are part of the library were not affected.");
	}

	_finalizeRestore();
}

sub handleExternalStartElement {
	my ($p, $element) = @_;

	if ($extInEntry || $extInPlayer) {
		$extCurrentKey = $element;
		$extInValue = 1;
		$extRestoreItem{$extCurrentKey} = '';
	}
	if ($element eq 'entry') {
		$extInEntry = 1;
	}
	if ($element eq 'player') {
		$extInPlayer = 1;
	}
}

sub handleExternalCharElement {
	my ($p, $value) = @_;

	if ($extInValue && $extCurrentKey) {
		$extRestoreItem{$extCurrentKey} .= $value;
	}
}

sub handleExternalEndElement {
	my ($p, $element) = @_;
	$extInValue = 0;

	if ($extInEntry && $element eq 'entry') {
		$extInEntry = 0;

		my $curEntry = \%extRestoreItem;
		my $isLocalEntry = !($curEntry->{'remote'} || 0);
		my $currentOS = Slim::Utils::OSDetect::details()->{'os'} || '';
		my $isCrossOS = !defined($extBackupSourceOS) || $extBackupSourceOS ne $currentOS;

		if ($isLocalEntry && $isCrossOS) {
			# This entry's URL is a local file path from a different OS. It cannot be resolved against tracks on this system.
			# So importing it would only leave an orphaned & unusable play_history row.
			# Remote entries that are part of the library are unaffected and still imported below.
			$extSkippedCount++;
		} else {
			my $imported = Plugins::AlternativePlayCount::Storage->importPlayHistoryEntry({
				url => Encode::decode('utf8', unescape($curEntry->{'url'})),
				urlmd5 => $curEntry->{'urlmd5'},
				musicbrainz_id => $curEntry->{'musicbrainzid'} || undef,
				played => $curEntry->{'played'},
				rating => $curEntry->{'rating'} || undef,
				remote => $curEntry->{'remote'} || 0,
				client_id => $curEntry->{'clientid'} ? Encode::decode('utf8', unescape($curEntry->{'clientid'})) : undef,
			});
			if ($imported) { $extPlayHistoryRestoredCount++; } else { $extRestoreErrors++; }
		}

		$restoreCombinedItemsDone++;
		if ($restoreCombinedTotal) {
			$prefs->set('backuprestoreprogresspercentage', sprintf("%.0f", ($restoreCombinedItemsDone / $restoreCombinedTotal) * 100));
		}
		%extRestoreItem = ();
	}

	if ($extInPlayer && $element eq 'player') {
		$extInPlayer = 0;

		my $curPlayer = \%extRestoreItem;
		if ($curPlayer->{'mac'}) {
			Plugins::AlternativePlayCount::Storage->savePlayer({
				mac => Encode::decode('utf8', unescape($curPlayer->{'mac'})),
				name => $curPlayer->{'name'} ? Encode::decode('utf8', unescape($curPlayer->{'name'})) : undef,
				model => $curPlayer->{'model'} ? Encode::decode('utf8', unescape($curPlayer->{'model'})) : undef,
				last_seen => $curPlayer->{'lastseen'},
			});
			$extPlayerRestoredCount++;
		} else {
			$log->warn('External backup file: skipping player entry without a MAC address');
			$extRestoreErrors++;
		}

		$restoreCombinedItemsDone++;
		if ($restoreCombinedTotal) {
			$prefs->set('backuprestoreprogresspercentage', sprintf("%.0f", ($restoreCombinedItemsDone / $restoreCombinedTotal) * 100));
		}
		%extRestoreItem = ();
	}

	if ($element eq 'APCExternalData') {
		$extRestoreDone = 1;
	}
}


## CustomSkip filters ##

sub getCustomSkipFilterTypes {
	my @result = ();

	my %recentlyplayedtracks = (
		'id' => 'alternativeplaycount_recentlyplayedtrack',
		'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_TRACKSRECENTLYPLAYED_NAME"),
		'filtercategory' => 'songs',
		'description' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_TRACKSRECENTLYPLAYED_DESC"),
		'parameters' => [
			{
				'id' => 'time',
				'type' => 'singlelist',
				'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_TRACKSRECENTLYPLAYED_PARAM_NAME"),
				'data' => '300=5 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',600=10 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',900=15 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',1800=30 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',3600=1 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOUR").',7200=2 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',10800=3 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',21600=6 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',43200=12 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',86400=24 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',259200=3 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_DAYS").',604800=1 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_WEEK"),
				'value' => 3600
			}
		]
	);
	push @result, \%recentlyplayedtracks;

	my %recentlyskippedtracks = (
		'id' => 'alternativeplaycount_recentlyskippedtrack',
		'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_TRACKSRECENTLYSKIPPED_NAME"),
		'filtercategory' => 'songs',
		'description' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_TRACKSRECENTLYSKIPPED_DESC"),
		'parameters' => [
			{
				'id' => 'time',
				'type' => 'singlelist',
				'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_TRACKSRECENTLYSKIPPED_PARAM_NAME"),
				'data' => '300=5 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',600=10 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',900=15 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',1800=30 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',3600=1 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOUR").',7200=2 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',10800=3 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',21600=6 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',43200=12 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',86400=24 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',259200=3 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_DAYS").',604800=1 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_WEEK"),
				'value' => 3600
			}
		]
	);
	push @result, \%recentlyskippedtracks;

	my %recentlyplayedsimilartracksbysameartist = (
		'id' => 'alternativeplaycount_recentlyplayedsimilartrackbysameartist',
		'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_RACKSRECENTLYPLAYEDSIMILARBYSAMEARTIST_NAME"),
		'filtercategory' => 'songs',
		'description' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_RACKSRECENTLYPLAYEDSIMILARBYSAMEARTIST_DESC"),
		'parameters' => [
			{
				'id' => 'time',
				'type' => 'singlelist',
				'name' => string("PLUGIN_CUSTOMSKIP3_FILTERS_TRACKSRECENTLYPLAYED_PARAM_NAME"),
				'data' => '300=5 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_MINS").',600=10 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_MINS").',900=15 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_MINS").',1800=30 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_MINS").',3600=1 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOUR").',7200=2 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOURS").',10800=3 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOURS").',21600=6 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOURS").',43200=12 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOURS").',86400=24 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOURS").',259200=3 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_DAYS").',604800=1 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_WEEK"),
				'value' => 3600
			},
			{
				'id' => 'similarityval',
				'type' => 'numberrange',
				'minvalue' => 50,
				'maxvalue' => 100,
				'stepvalue' => 1,
				'name' => string("PLUGIN_CUSTOMSKIP3_FILTERS_TRACKTITLESIMILARITYVAL_PARAM_NAME"),
				'value' => 85
			},
		]
	);
	push @result, \%recentlyplayedsimilartracksbysameartist;

	my %highapcskipcount = (
		'id' => 'alternativeplaycount_highapcskipcount',
		'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_HIGHAPCSKIPCOUNT_NAME"),
		'filtercategory' => 'songs',
		'description' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_HIGHAPCSKIPCOUNT_DESC"),
		'parameters' => [
			{
				'id' => 'apcskipcount',
				'type' => 'singlelist',
				'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_HIGHAPCSKIPCOUNT_PARAM_NAME"),
				'data' => '1=1,5=5,10=10,20=20,30=30,40=40,50=50,60=60,70=70,80=80,90=90,100=100',
				'value' => 3600
			}
		]
	);
	push @result, \%highapcskipcount;

	my %recentlyplayedalbums = (
		'id' => 'alternativeplaycount_recentlyplayedalbum',
		'name' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_RECENTLYPLAYEDALBUM_NAME'),
		'filtercategory' => 'albums',
		'description' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_RECENTLYPLAYEDALBUM_DESC'),
		'parameters' => [
			{
				'id' => 'time',
				'type' => 'singlelist',
				'name' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_RECENTLYPLAYEDALBUM_PARAM_NAME'),
				'data' => '300=5 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',600=10 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',900=15 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',1800=30 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',3600=1 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOUR").',7200=2 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',10800=3 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',21600=6 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',43200=12 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',86400=24 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',259200=3 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_DAYS").',604800=1 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_WEEK"),
				'value' => 900
			}
		]
	);
	push @result, \%recentlyplayedalbums;

	my %recentlyplayedartists = (
		'id' => 'alternativeplaycount_recentlyplayedartist',
		'name' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_RECENTLYPLAYEDARTIST_NAME'),
		'filtercategory' => 'artists',
		'description' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_RECENTLYPLAYEDARTIST_DESC'),
		'parameters' => [
			{
				'id' => 'time',
				'type' => 'singlelist',
				'name' => string('PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_RECENTLYPLAYEDARTIST_PARAM_NAME'),
				'data' => '300=5 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',600=10 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',900=15 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',1800=30 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_MINS").',3600=1 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOUR").',7200=2 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',10800=3 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',21600=6 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',43200=12 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',86400=24 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_HOURS").',259200=3 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_DAYS").',604800=1 '.string("PLUGIN_ALTERNATIVEPLAYCOUNT_LANGSTRINGS_TIME_WEEK"),
				'value' => 900
			}
		]
	);
	push @result, \%recentlyplayedartists;

	my %recentlyplayedcomposers = (
		'id' => 'alternativeplaycount_recentlyplayedcomposer',
		'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_RECENTLYPLAYEDCOMPOSER_NAME"),
		'filtercategory' => 'composers',
		'description' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_RECENTLYPLAYEDCOMPOSER_DESC"),
		'parameters' => [
			{
				'id' => 'time',
				'type' => 'singlelist',
				'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_RECENTLYPLAYEDARTIST_PARAM_NAME"),
				'data' => '300=5 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_MINS").',600=10 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_MINS").',900=15 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_MINS").',1800=30 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_MINS").',3600=1 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOUR").',7200=2 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOURS").',10800=3 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOURS").',21600=6 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOURS").',43200=12 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOURS").',86400=24 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_HOURS").',259200=3 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_DAYS").',604800=1 '.string("PLUGIN_CUSTOMSKIP3_LANGSTRINGS_TIME_WEEK"),
				'value' => 600
			}
		]
	);
	push @result, \%recentlyplayedcomposers;

	my %dpsvhigh = (
		'id' => 'alternativeplaycount_dpsvhigh',
		'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_DPSVHIGH_NAME"),
		'description' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_DPSVHIGH_DESC"),
		'filtercategory' => 'songs',
		'parameters' => [
			{
				'id' => 'dpsv',
				'type' => 'singlelist',
				'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_DPSVHIGH_PARAM_NAME"),
				'data' => '-100=-100,-90=-90,-80=-80,-70=-70,-60=-60,-50=-50,-40=-40,-30=-30,-20=-20,-10=-10,0=0,10=10,20=20,30=30,40=40,50=50,60=60,70=70,80=80,90=90',
				'value' => 0
			}
		]
	);
	push @result, \%dpsvhigh;

	my %dpsvlow = (
		'id' => 'alternativeplaycount_dpsvlow',
		'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_DPSVLOW_NAME"),
		'description' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_DPSVLOW_DESC"),
		'filtercategory' => 'songs',
		'parameters' => [
			{
				'id' => 'dpsv',
				'type' => 'singlelist',
				'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_DPSVLOW_PARAM_NAME"),
				'data' => '-90=-90,-80=-80,-70=-70,-60=-60,-50=-50,-40=-40,-30=-30,-20=-20,-10=-10,0=0,10=10,20=20,30=30,40=40,50=50,60=60,70=70,80=80,90=90,100=100',
				'value' => 0
			}
		]
	);
	push @result, \%dpsvlow;

	my %dpsvexactrounded = (
		'id' => 'alternativeplaycount_dpsvexactrounded',
		'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_DPSVEXACTROUNDED_NAME"),
		'description' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_DPSVEXACTROUNDED_DESC"),
		'filtercategory' => 'songs',
		'parameters' => [
			{
				'id' => 'dpsv',
				'type' => 'singlelist',
				'name' => string("PLUGIN_ALTERNATIVEPLAYCOUNT_CUSTOMSKIP_DPSVEXACTROUNDED_PARAM_NAME"),
				'data' => '-100=-100,-90=-90,-80=-80,-70=-70,-60=-60,-50=-50,-40=-40,-30=-30,-20=-20,-10=-10,0=0,10=10,20=20,30=30,40=40,50=50,60=60,70=70,80=80,90=90,100=100',
				'value' => 0
			}
		]
	);
	push @result, \%dpsvexactrounded;

	return \@result;
}

sub checkCustomSkipFilterType {
	my ($client, $filter, $track, $lookaheadonly, $index) = @_;

	my $currentTime = time();
	my $parameters = $filter->{'parameter'};
	my $dbh = Slim::Schema->dbh;
	my $result = 0;
	if ($filter->{'id'} eq 'alternativeplaycount_recentlyplayedtrack') {
		for my $parameter (@{$parameters}) {
			if ($parameter->{'id'} eq 'time') {
				my $times = $parameter->{'value'};
				my $time = $times->[0] if (defined($times) && scalar(@{$times}) > 0);

				my $urlmd5 = $track->urlmd5;
				if (defined($urlmd5)) {
					my $lastPlayed;
					my $sth = $dbh->prepare("select ifnull(alternativeplaycount.lastPlayed, 0) from alternativeplaycount where alternativeplaycount.urlmd5 = ?");
					eval {
						$sth->bind_param(1, $urlmd5);
						$sth->execute();
						$sth->bind_columns(undef, \$lastPlayed);
						$sth->fetch();
					};
					if ($@) {
						$log->error("Error executing SQL: $@");
					}
					$sth->finish();
					if (defined($lastPlayed) && (!defined($client->pluginData('markedAsPlayed')) || (defined($client->pluginData('markedAsPlayed')) && $client->pluginData('markedAsPlayed') ne $track->urlmd5))) {
						if (time() - $lastPlayed < $time) {
							return 1;
						}
					}
				}
				last;
			}
		}
	} elsif ($filter->{'id'} eq 'alternativeplaycount_recentlyskippedtrack') {
		for my $parameter (@{$parameters}) {
			if ($parameter->{'id'} eq 'time') {
				my $times = $parameter->{'value'};
				my $time = $times->[0] if (defined($times) && scalar(@{$times}) > 0);

				my $urlmd5 = $track->urlmd5;
				if (defined($urlmd5)) {
					my $lastSkipped;
					my $sth = $dbh->prepare("select ifnull(alternativeplaycount.lastSkipped, 0) from alternativeplaycount where alternativeplaycount.urlmd5 = ?");
					eval {
						$sth->bind_param(1, $urlmd5);
						$sth->execute();
						$sth->bind_columns(undef, \$lastSkipped);
						$sth->fetch();
					};
					if ($@) {
						$log->error("Error executing SQL: $@");
					}
					$sth->finish();
					if (defined($lastSkipped) && $lastSkipped > 0) {
						if (time() - $lastSkipped < $time) {
							return 1;
						}
					}
				}
				last;
			}
		}
	} elsif ($filter->{'id'} eq 'alternativeplaycount_recentlyplayedsimilartrackbysameartist') {
		require String::LCSS;
		my $started = time();
		my $curTitle = $track->title;
		my $curTitleNormalised = normaliseTrackTitle($curTitle);
		my $artist = $track->artist;

		if (defined($artist) && defined($curTitle)) {
			# get available track titles for current artist
			my @artistTracks = ();
			my ($trackTitle, $trackTitleSearch, $lastPlayed);
			my $dbh = Slim::Schema->dbh;
			my $sth = $dbh->prepare("select tracks.title,tracks.titlesearch,ifnull(alternativeplaycount.lastPlayed,0) from tracks, alternativeplaycount, contributor_track where tracks.urlmd5 = alternativeplaycount.urlmd5 and tracks.id = contributor_track.track and contributor_track.contributor = ? and tracks.id != ? group by tracks.id");
			eval {
				$sth->bind_param(1, $artist->id);
				$sth->bind_param(2, $track->id);
				$sth->execute();
				$sth->bind_columns(undef, \$trackTitle, \$trackTitleSearch, \$lastPlayed);
				while ($sth->fetch()) {
					push @artistTracks, {'lastplayed' => $lastPlayed, 'tracktitle' => $trackTitle, 'tracktitlesearch' => $trackTitleSearch}
				}
			};
			if ($@) {
				$log->error("Error executing SQL: $@");
			}
			$sth->finish();

			main::INFOLOG && $log->is_info && $log->info("Checking playlist track '".$track->titlesearch."' against all tracks by artist '".$track->artist->name."'");
			if (scalar @artistTracks > 0) {
				my ($recentlyPlayedPeriod, $similarityThreshold);
				# get filter param values
				for my $parameter (@{$parameters}) {
					if ($parameter->{'id'} eq 'time') {
						my $times = $parameter->{'value'};
						$recentlyPlayedPeriod = $times->[0] if (defined($times) && scalar(@{$times}) > 0);
					}
					if ($parameter->{'id'} eq 'similarityval') {
						my $similarityVals = $parameter->{'value'};
						$similarityThreshold = $similarityVals->[0] if (defined($similarityVals) && scalar(@{$similarityVals}) > 0);
					}
				}

				foreach (@artistTracks) {
					my $lastPlayed = $_->{'lastplayed'};
					my $thisTrackTitle = $_->{'tracktitle'};

					if (defined($lastPlayed) && defined($thisTrackTitle)) {
						# next if not played in specified recent period
						if (time() - $lastPlayed >= $recentlyPlayedPeriod) {
							main::DEBUGLOG && $log->is_debug && $log->debug('- Track NOT played recently: '.$_->{'tracktitlesearch'});
							next;
						}

						# calc LCSS/similarity
						main::INFOLOG && $log->is_info && $log->info('-- Track played recently, checking similarity: '.$_->{'tracktitlesearch'});

						my $thisTitleNormalised = normaliseTrackTitle($thisTrackTitle);
						main::DEBUGLOG && $log->is_debug && $log->debug("-- currentTrackTitle normalised = $curTitleNormalised");
						main::DEBUGLOG && $log->is_debug && $log->debug("-- thisTrackTitle normalised = $thisTitleNormalised");

						my @result = String::LCSS::lcss($curTitleNormalised, $thisTitleNormalised);
						main::DEBUGLOG && $log->is_debug && $log->debug('-- Longest common substring = '.Data::Dump::dump($result[0]));

						if ($result[0] && length($result[0]) > 3) { # returns undef if LCSS = zero or 1
							# similarity = max. length LCSS/track title
							my $similarity = max(length($result[0])/length($curTitleNormalised), length($result[0])/length($thisTitleNormalised)) * 100;
							main::DEBUGLOG && $log->is_debug && $log->debug('--- longest common substring = '.$result[0]);
							main::INFOLOG && $log->is_info && $log->info('--- Similarity = '.Data::Dump::dump($similarity)."\t-- ".$_->{'tracktitlesearch'});

							# skip if above similarity threshold
							if ($similarity > $similarityThreshold) {
								main::INFOLOG && $log->is_info && $log->info(">>> SKIPPING similar playlist track: $curTitle");
								main::DEBUGLOG && $log->is_debug && $log->debug('--- filter exec time = '.(time()-$started).' secs.');
								main::INFOLOG && $log->is_info && $log->info("\n");
								return 1;
							} else {
								main::INFOLOG && $log->is_info && $log->info("--- Similarity of tracks is below user-specified minimum value.");
							}
						} else {
							main::INFOLOG && $log->is_info && $log->info("--- Tracks don't have a common substring with the minimum length.");
							next;
						}
					}
				}
				main::DEBUGLOG && $log->is_debug && $log->debug('Filter exec time = '.(time()-$started).' secs.');
				main::INFOLOG && $log->is_info && $log->info("\n");
			} else {
				main::INFOLOG && $log->is_info && $log->info("- Found no further tracks by artist '".$track->artist->name."'.");
				main::INFOLOG && $log->is_info && $log->info("\n");
			}
		}
	} elsif ($filter->{'id'} eq 'alternativeplaycount_highapcskipcount') {
		for my $parameter (@{$parameters}) {
			if ($parameter->{'id'} eq 'apcskipcount') {
				my $skipCountValues = $parameter->{'value'};
				my $skipCountMax = $skipCountValues->[0] if (defined($skipCountValues) && scalar(@{$skipCountValues}) > 0);

				my $urlmd5 = $track->urlmd5;
				if (defined($urlmd5)) {
					my $skipCount;
					my $sth = $dbh->prepare("select ifnull(alternativeplaycount.skipCount, 0) from alternativeplaycount where alternativeplaycount.urlmd5 = ?");
					eval {
						$sth->bind_param(1, $urlmd5);
						$sth->execute();
						$sth->bind_columns(undef, \$skipCount);
						$sth->fetch();
					};
					if ($@) {
						$log->error("Error executing SQL: $@");
					}
					$sth->finish();
					if (defined($skipCount) && !defined($client->pluginData('markedAsPlayed'))) {
						if ($skipCount > $skipCountMax) {
							return 1;
						}
					}
				}
				last;
			}
		}
	} elsif ($filter->{'id'} eq 'alternativeplaycount_recentlyplayedartist') {
		for my $parameter (@{$parameters}) {
			if ($parameter->{'id'} eq 'time') {
				my $times = $parameter->{'value'};
				my $time = $times->[0] if (defined($times) && scalar(@{$times}) > 0);

				my $artist = $track->artist;
				if (defined($artist)) {
					my $lastPlayed;
					my $sth = $dbh->prepare("select max(ifnull(alternativeplaycount.lastPlayed,0)) from tracks, alternativeplaycount, contributor_track where tracks.urlmd5 = alternativeplaycount.urlmd5 and tracks.id = contributor_track.track and contributor_track.contributor = ?");
					eval {
						$sth->bind_param(1, $artist->id);
						$sth->execute();
						$sth->bind_columns(undef, \$lastPlayed);
						$sth->fetch();
					};
					if ($@) {
						$log->error("Error executing SQL: $@");
					}
					$sth->finish();
					if (defined($lastPlayed) && (!defined($client->pluginData('markedAsPlayed')) || (defined($client->pluginData('markedAsPlayed')) && $client->pluginData('markedAsPlayed') ne $track->urlmd5))) {
						if (time() - $lastPlayed < $time) {
							return 1;
						}
					}
				}
				last;
			}
		}
	} elsif ($filter->{'id'} eq 'alternativeplaycount_recentlyplayedcomposer') {
		for my $parameter (@{$parameters}) {
			if ($parameter->{'id'} eq 'time') {
				my $times = $parameter->{'value'};
				my $time = $times->[0] if (defined($times) && scalar(@{$times}) > 0);
				my $trackID = $track->id;

				my $composerName;
				my $dbh = Slim::Schema->dbh;
				my $sthComposerName = $dbh->prepare("select contributors.namesearch from contributors join contributor_track on contributors.id = contributor_track.contributor join tracks on contributor_track.track = tracks.id where contributor_track.role = 2 and tracks.id = ?");
				eval {
					$sthComposerName->execute($trackID);
					$composerName = $sthComposerName->fetchrow || '';
				};
				if ($@) {
					$log->error("Error executing SQL: $@");
				}
				$sthComposerName->finish();

				if ($composerName) {
					my $lastPlayed;
					my $sth = $dbh->prepare("select max(ifnull(alternativeplaycount.lastPlayed,0)) from tracks, alternativeplaycount, contributor_track, contributors where tracks.urlmd5 = alternativeplaycount.urlmd5 and tracks.id = contributor_track.track and contributor_track.contributor = contributors.id and contributors.namesearch = ? and contributor_track.role = 2");
					eval {
						$sth->execute($composerName);
						$lastPlayed = $sth->fetchrow || 0;
					};
					if ($@) {
						$log->error("Error executing SQL: $@");
					}
					$sth->finish();

					if ($lastPlayed) {
						if ((time() - $lastPlayed) < $time) {
							return 1;
						}
					}
				}
				last;
			}
		}
	} elsif ($filter->{'id'} eq 'alternativeplaycount_recentlyplayedalbum') {
		for my $parameter (@$parameters) {
			if ($parameter->{'id'} eq 'time') {
				my $times = $parameter->{'value'};
				my $time = $times->[0] if (defined($times) && scalar(@{$times}) > 0);

				my $album = $track->album;
				if (defined($album)) {
					my $lastPlayed;
					my $sth = $dbh->prepare("select max(ifnull(alternativeplaycount.lastPlayed,0)) from tracks, alternativeplaycount where tracks.urlmd5 = alternativeplaycount.urlmd5 and tracks.album = ?");
					eval {
						$sth->bind_param(1, $album->id);
						$sth->execute();
						$sth->bind_columns(undef, \$lastPlayed);
						$sth->fetch();
					};
					if ($@) {
						$log->error("Error executing SQL: $@");
					}
					$sth->finish();
					if (defined($lastPlayed) && (!defined($client->pluginData('markedAsPlayed')) || (defined($client->pluginData('markedAsPlayed')) && $client->pluginData('markedAsPlayed') ne $track->urlmd5))) {
						if (time() - $lastPlayed < $time) {
							return 1;
						}
					}
				}
				last;
			}
		}
	} elsif ($filter->{'id'} eq 'alternativeplaycount_dpsvhigh') {
		for my $parameter (@$parameters) {
			if ($parameter->{'id'} eq 'dpsv') {
				my $dpsv_paramvals = $parameter->{'value'};
				my $dpsv_selected = $dpsv_paramvals->[0] if (defined($dpsv_paramvals) && scalar(@{$dpsv_paramvals}) > 0);

				my $urlmd5 = $track->urlmd5;
				if ($urlmd5) {
					my $dpsv;
					my $sth = $dbh->prepare("select ifnull(alternativeplaycount.dynPSval, 0) from alternativeplaycount where alternativeplaycount.urlmd5 = ?");
					eval {
						$sth->execute($urlmd5);
						$sth->bind_columns(undef, \$dpsv);
						$sth->fetch();
					};
					if ($@) {
						$log->error("Error executing SQL: $@");
					}
					$sth->finish();
					if (defined($dpsv) && $dpsv > $dpsv_selected) {
						return 1;
					}
				}
				last;
			}
		}
	} elsif ($filter->{'id'} eq 'alternativeplaycount_dpsvlow') {
		for my $parameter (@$parameters) {
			if ($parameter->{'id'} eq 'dpsv') {
				my $dpsv_paramvals = $parameter->{'value'};
				my $dpsv_selected = $dpsv_paramvals->[0] if (defined($dpsv_paramvals) && scalar(@{$dpsv_paramvals}) > 0);

				my $urlmd5 = $track->urlmd5;
				if ($urlmd5) {
					my $dpsv;
					my $sth = $dbh->prepare("select ifnull(alternativeplaycount.dynPSval, 0) from alternativeplaycount where alternativeplaycount.urlmd5 = ?");
					eval {
						$sth->execute($urlmd5);
						$sth->bind_columns(undef, \$dpsv);
						$sth->fetch();
					};
					if ($@) {
						$log->error("Error executing SQL: $@");
					}
					$sth->finish();
					if (defined($dpsv) && $dpsv < $dpsv_selected) {
						return 1;
					}
				}
				last;
			}
		}
	} elsif ($filter->{'id'} eq 'alternativeplaycount_dpsvexactrounded') {
		for my $parameter (@$parameters) {
			if ($parameter->{'id'} eq 'dpsv') {
				my $dpsv_paramvals = $parameter->{'value'};
				my $dpsv_selected = $dpsv_paramvals->[0] if (defined($dpsv_paramvals) && scalar(@{$dpsv_paramvals}) > 0);

				my $urlmd5 = $track->urlmd5;
				if ($urlmd5) {
					my $dpsv;
					my $sth = $dbh->prepare("select ifnull(alternativeplaycount.dynPSval, 0) from alternativeplaycount where alternativeplaycount.urlmd5 = ?");
					eval {
						$sth->execute($urlmd5);
						$sth->bind_columns(undef, \$dpsv);
						$sth->fetch();
					};
					if ($@) {
						$log->error("Error executing SQL: $@");
					}
					$sth->finish();
					if (defined($dpsv)) {
						my $roundedDPSV;
						if ($dpsv >= 0) {
							$roundedDPSV = floor(($dpsv + 5) / 10) * 10;
						} else {
							$roundedDPSV = ceil(($dpsv - 5) / 10) * 10;
						}

						if (defined($roundedDPSV) && $roundedDPSV == $dpsv_selected) {
							return 1;
						}
					}
				}
				last;
			}
		}
	}

	return 0;
}


## auto-increase DPSV

sub autoIncDpsvScheduler {
	main::DEBUGLOG && $log->is_debug && $log->debug('Checking autoIncDPSV scheduler');
	Slim::Utils::Timers::killTimers(undef, \&autoIncDpsvScheduler);

	if ($prefs->get('autoincdpsv_interval')) {
		if (Slim::Music::Import->stillScanning) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Library scan in progress. Postponing autoIncDPSV check.');
			Slim::Utils::Timers::setTimer(undef, time() + 60, \&autoIncDpsvScheduler);
			return;
		}

		my $interval = $prefs->get('autoincdpsv_interval') + 0;
		my $lastInc = $prefs->get('lastautoincdpsv') + 0;
		main::DEBUGLOG && $log->is_debug && $log->debug('interval = '.Data::Dump::dump($interval).' -- lastInc = '.Data::Dump::dump($lastInc));

		if (!$lastInc || (time() - $lastInc) >= $interval) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Increasing negative DPSV values now.');

			my $incVal = $prefs->get('autoincdpsv_value');
			my $dbh = Slim::Schema->dbh;
			eval { $dbh->do("update alternativeplaycount set dynPSval = min(ifnull(dynPSval, 0) + ?, 0) where ifnull(dynPSval, 0) < 0", undef, $incVal) };
			if ($@) { $log->error("Database error: $@"); }

			$prefs->set('lastautoincdpsv', time());
		} else {
			main::DEBUGLOG && $log->is_debug && $log->debug('Approx. '.parse_duration($lastInc + $interval - time()).' until next auto-increase of negative DPSV values.');
		}
		Slim::Utils::Timers::setTimer(undef, time() + 21600, \&autoIncDpsvScheduler);
	}
}


## playlist history

sub initPlayHistoryDB {
	require Plugins::AlternativePlayCount::Storage;
	Plugins::AlternativePlayCount::Storage->init();
}

sub applyPlayHistoryMenus {
	my $enabled = $prefs->get('playhistory');
	my $contextMenu = $enabled && $prefs->get('playhistory_contextmenu');
	my $homeMenu = $enabled && $prefs->get('playhistory_homemenu');

	Slim::Menu::TrackInfo->deregisterInfoProvider('zzzz_apcplayhistorytrack');
	Slim::Menu::AlbumInfo->deregisterInfoProvider('zzzz_apcplayhistoryalbum');
	Slim::Menu::ArtistInfo->deregisterInfoProvider('zzzz_apcplayhistoryartist');
	registerPlayHistoryContextMenus() if $contextMenu;

	if (main::WEBUI) {
		if ($homeMenu) {
			Slim::Plugin::Base->addWeight('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_MENUITEM', 85);
			Slim::Web::Pages->addPageLinks('browse', {'PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_MENUITEM' => 'plugins/AlternativePlayCount/playhistory?objecttype=all'});
			Slim::Web::Pages->addPageLinks('icons', {'PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_MENUITEM' => 'plugins/AlternativePlayCount/html/images/apc_icon_svg.png'});
		} else {
			Slim::Web::Pages->addPageLinks('browse', {'PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_MENUITEM' => undef});
			Slim::Web::Pages->addPageLinks('icons', {'PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_MENUITEM' => undef});
		}
	}

	if ($homeMenu && !$jiveHomeMenuActive) {
		registerPlayHistoryAllJiveMenu(__PACKAGE__);
		$jiveHomeMenuActive = 1;
	} elsif (!$homeMenu && $jiveHomeMenuActive) {
		unregisterPlayHistoryAllJiveMenu();
		$jiveHomeMenuActive = 0;
	}
}

sub registerPlayHistoryContextMenus {
	return unless $prefs->get('playhistory') && $prefs->get('playhistory_contextmenu');

	Slim::Menu::TrackInfo->registerInfoProvider(zzzz_apcplayhistorytrack => (
		after => 'zzzz_apcresettrackvals',
		func => sub { return playHistoryContextMenuHandler('track', @_); }
	));

	Slim::Menu::AlbumInfo->registerInfoProvider(zzzz_apcplayhistoryalbum => (
		after => 'bottom',
		func => sub { return playHistoryContextMenuHandler('album', @_); }
	));

	Slim::Menu::ArtistInfo->registerInfoProvider(zzzz_apcplayhistoryartist => (
		after => 'bottom',
		func => sub { return playHistoryContextMenuHandler('artist', @_); }
	));
}

sub playHistoryContextMenuHandler {
	my ($type, $client, $url, $obj, $remoteMeta, $tags) = @_;
	$tags ||= {};

	return unless $prefs->get('playhistory_contextmenu');

	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Warning: play history not available during library scan');
		return;
	}

	my ($objectID, $objectName, $urlmd5);
	if ($type eq 'track') {
		return unless $obj && blessed($obj);
		$objectID = $obj->id;
		$objectName = $obj->title;
		$urlmd5 = $obj->urlmd5;
	} elsif ($type eq 'album') {
		return unless $obj && blessed($obj);
		$objectID = $obj->id;
		$objectName = $obj->title;
	} elsif ($type eq 'artist') {
		return unless $obj && blessed($obj);
		$objectID = $obj->id;
		$objectName = $obj->name;
	} else {
		return;
	}

	my $menuItemTitle = ($type eq 'album') ? string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_MENUITEM_ALBUM')
						: ($type eq 'artist') ? string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_MENUITEM_ARTIST')
						: string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_MENUITEM');

	if ($tags->{menuMode}) {
		return {
			type => 'redirect',
			name => $menuItemTitle,
			jive => {
				actions => {
					go => {
						player => 0,
						cmd => ['alternativeplaycount', 'jiveplayhistoryclientsel', $type, ($type eq 'track' ? $urlmd5 : $objectID), escape($objectName), ($urlmd5 // '')],
					},
				}
			},
			favorites => 0,
			hide => 'ip3k',
		};
	} else {
		return {
			type => 'text',
			name => $menuItemTitle,
			hide => 'ip3k',
			objecttype => $type,
			objectid => ($type eq 'track' ? $urlmd5 : $objectID),
			objectname => escape($objectName),
			urlmd5 => ($urlmd5 // ''),
			web => {
				type => 'htmltemplate',
				value => 'plugins/AlternativePlayCount/html/playhistorylink.html',
			},
		};
	}
}

sub _playHistoryUnavailableToken {
	return 'PLUGIN_ALTERNATIVEPLAYCOUNT_SETTINGS_PLAYHISTORY_DISABLEDHINT' if !$prefs->get('playhistory');
	return 'PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_SCANNING' if Slim::Music::Import->stillScanning;
	return;
}

sub _isMaterialCaller {
	my $request = shift;
	return (defined($request->{'_connectionid'}) && $request->{'_connectionid'} =~ 'Slim::Web::HTTP::ClientConn' && defined($request->{'_source'}) && $request->{'_source'} eq 'JSONRPC') ? 1 : 0;
}

sub _jivePlayHistoryUnavailable {
	my ($request, $token) = @_;
	if (_isMaterialCaller($request)) {
		$request->addResultLoop('item_loop', 0, 'type', 'text');
		$request->addResultLoop('item_loop', 0, 'style', 'itemNoAction');
		$request->addResultLoop('item_loop', 0, 'text', string($token));
		$request->addResult('count', 1);
	} else {
		$request->addResult('window', {textarea => string($token)});
		$request->addResult('count', 0);
	}
	$request->addResult('offset', 0);
	$request->setStatusDone();
}

sub playHistoryWeb {
	my ($client, $params) = @_;

	if (my $unavailableToken = _playHistoryUnavailableToken()) {
		$params->{clientlist} = [];
		$params->{selectedclient} = '';
		$params->{historyitems} = undef;
		$params->{itemcount} = 0;
		$params->{unavailablemsg} = string($unavailableToken);
		return Slim::Web::HTTP::filltemplatefile('plugins/AlternativePlayCount/html/playhistorylist.html', $params);
	}

	my $type = $params->{objecttype};
	my $objectID = $params->{objectid};
	my $clientID = $params->{clientid} // '';
	my $limit = $prefs->get('playhistory_maxdisplayitems');

	# grouping only applies to the list of all plays
	my $isAll = (!defined $type || $type eq '' || $type eq 'all') ? 1 : 0;
	my $groupBy = 'none';
	if ($isAll) {
		if (defined $params->{groupby} && $params->{groupby} =~ /^(?:none|album|artist)$/) {
			$groupBy = $params->{groupby};
			$prefs->set('playhistory_groupby', $groupBy) if $groupBy ne _getPlayHistoryGroupMode();
		} else {
			$groupBy = _getPlayHistoryGroupMode();
		}
	}
	$params->{groupby} = $groupBy;
	$params->{groupselectable} = $isAll;
	my %expand;
	if ($groupBy ne 'none' && defined $params->{expand} && $params->{expand} =~ /^\d+(?:,\d+)*$/) {
		%expand = map { $_ => 1 } split(/,/, $params->{expand});
	}
	my @opened = sort { $a <=> $b } keys %expand;

	# build client list for dropdown: id => name
	my $clientList = _getPlayHistoryClients();
	unshift @{$clientList}, {id => '', name => string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_ALLPLAYERS')};
	$params->{clientlist} = $clientList;
	$params->{selectedclient} = $clientID;

	# client name lookup for third line (exclude the leading 'All players' entry)
	my %clientNames = map { $_->{id} => ($_->{displayname} // $_->{name}) } grep { $_->{id} ne '' } @{$clientList};

	# date navigation applies to the list of all plays only
	my $periodInfo = $isAll ? _parsePlayHistoryPeriod($params->{period}) : undef;
	$params->{periodcurrent} = $periodInfo ? $periodInfo->{period} : '';
	$params->{browsemode} = ($isAll && $params->{browse}) ? 1 : 0;
	if ($params->{browsemode} && _setPlayHistoryBrowseParams($params, $periodInfo, ($clientID ne '' ? $clientID : undef), $limit)) {
		return Slim::Web::HTTP::filltemplatefile('plugins/AlternativePlayCount/html/playhistorylist.html', $params);
	}

	require Plugins::AlternativePlayCount::Storage;
	my $total = 0;
	my $history = Plugins::AlternativePlayCount::Storage->getPlayHistory({
		type => $type,
		id => $objectID,
		client_id => ($clientID ne '' ? $clientID : undef),
		limit => $limit,
		from => ($periodInfo ? $periodInfo->{from} : undef),
		to => ($periodInfo ? $periodInfo->{to} : undef),
		total_ref => ($isAll ? \$total : undef),
	});
	$history = _applyPlayHistoryGrouping($history, $groupBy, \%expand) if $groupBy ne 'none';

	$params->{periodcrumbs} = _getPlayHistoryPeriodCrumbs($periodInfo ? $periodInfo->{period} : undef, 0);
	if ($isAll && $total > $limit) {
		$params->{truncatedhint} = sprintf(string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_NEWESTOF'), $limit, $total);
		$params->{truncatedbrowse} = (!$periodInfo || $periodInfo->{level} ne 'day') ? 1 : 0;
	}

	# enrich each history entry with track metadata from LMS
	my $dbh = Slim::Schema->dbh;

	my $sth = $dbh->prepare_cached('SELECT tracks.title, tracks.id, albums.title, albums.id, albums.artwork FROM tracks JOIN albums ON tracks.album = albums.id WHERE tracks.urlmd5 = ? LIMIT 1');
	my $sth_rating = $dbh->prepare_cached('SELECT ifnull(tracks_persistent.rating, 0) FROM tracks_persistent WHERE tracks_persistent.urlmd5 = ? LIMIT 1');
	my $sth_artist = $dbh->prepare_cached('SELECT contributors.name, contributors.id FROM contributor_track JOIN contributors ON contributor_track.contributor = contributors.id WHERE contributor_track.track = ? AND contributor_track.role = ? LIMIT 1');
	my $sth_albumartist = $dbh->prepare_cached('SELECT contributors.name, contributors.id FROM albums JOIN contributors ON albums.contributor = contributors.id WHERE albums.id = ? LIMIT 1');

	my $showinvalid = $prefs->get('playhistory_showinvalidtracks');
	my $showRawRatingVal = $prefs->get('playhistory_showrawrating');
	my @filteredHistory;

	foreach my $entry (@{$history}) {
		my ($title, $trackid, $album, $albumid, $artworkid);
		eval {
			$sth->execute($entry->{urlmd5});
			($title, $trackid, $album, $albumid, $artworkid) = $sth->fetchrow_array();
		};
		if ($@) { $log->error("SQL error: $@"); }

		my $inLibrary = defined $trackid;
		next if !$inLibrary && !$showinvalid;

		if ($inLibrary) {
			my $currentRating = 0;
			eval {
				$sth_rating->execute($entry->{urlmd5});
				($currentRating) = $sth_rating->fetchrow_array();
			};
			if ($@) { $log->error("SQL error: $@"); }
			$currentRating //= 0;

			$entry->{tracktitle} = Slim::Utils::Unicode::utf8decode(trimStringLength($title, 70), 'utf8');
			$entry->{trackname} = $entry->{tracktitle};
			$entry->{tracktitle} .= getAppendedRatingText($currentRating) if $currentRating > 0;
			$entry->{trackid} = $trackid;
			$entry->{albumtitle} = Slim::Utils::Unicode::utf8decode(trimStringLength($album // '', 80), 'utf8');
			$entry->{albumid} = $albumid // '';
			$entry->{artworkid} = $artworkid // '';

			# artist fallback: role 1 -> role 6 -> role 5
			my ($artistName, $artistID) = _getTrackArtist($sth_artist, $trackid);
			$entry->{artistname} = Slim::Utils::Unicode::utf8decode(trimStringLength($artistName, 80), 'utf8');
			$entry->{artistid} = $artistID;
		} else {
			# not in library: only url, no metadata
			$entry->{tracktitle} = Slim::Utils::Unicode::utf8decode(trimStringLength($entry->{url} // '', 70), 'utf8');
			$entry->{trackid} = '';
			$entry->{albumtitle} = '';
			$entry->{albumid} = '';
			$entry->{artworkid} = '';
			$entry->{artistname} = '';
			$entry->{artistid} = '';
		}

		$entry->{played_formatted} = Slim::Utils::DateTime::shortDateF($entry->{played}) . ' ' . strftime('%H:%M', localtime($entry->{played}));
		my $rawRating = $entry->{rating} // 0;
		$entry->{rating_at_play} = $rawRating > 0 ? formatRatingForDisplay($rawRating, $showRawRatingVal) : 0;
		my $pname = $clientNames{$entry->{client_id}};
		$entry->{playername} = $pname // (string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_UNKNOWNPLAYER') . ' (' . ($entry->{client_id} // '') . ')');
		if ($entry->{grouphead}) {
			$entry->{groupmode} = $groupBy;
			$entry->{headtitle} = ($groupBy eq 'album') ? $entry->{albumtitle} : $entry->{artistname};
			$entry->{groupinfo} = sprintf(string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_GROUPPLAYS'), $entry->{groupcount});
			$entry->{played_formatted} = _formatPlayHistoryRange($entry->{played}, $entry->{groupoldest});
			if ($groupBy eq 'album' && $entry->{albumid} ne '') {
				# album artist of the group, not the artist of the newest track
				my ($albumArtist, $albumArtistID) = _getAlbumArtist($sth_albumartist, $entry->{albumid});
				if (defined $albumArtist && $albumArtist ne '') {
					$entry->{artistname} = Slim::Utils::Unicode::utf8decode(trimStringLength($albumArtist, 80), 'utf8');
					$entry->{artistid} = $albumArtistID;
				}
			}
			$entry->{expandtoggle} = join(',', $entry->{groupopen} ? grep { $_ != $entry->{groupid} } @opened : (@opened, $entry->{groupid}));
		}
		push @filteredHistory, $entry;
	}

	$sth->finish();
	$sth_rating->finish();
	$sth_artist->finish();
	$sth_albumartist->finish();

	$params->{historyitems} = scalar(@filteredHistory) > 0 ? \@filteredHistory : undef;
	$params->{itemcount} = scalar(@filteredHistory);

	return Slim::Web::HTTP::filltemplatefile('plugins/AlternativePlayCount/html/playhistorylist.html', $params);
}

sub _jivePlayHistoryClientSel {
	my $request = shift;

	if ($request->isNotCommand([['alternativeplaycount'], ['jiveplayhistoryclientsel']])) {
		$request->setStatusBadDispatch();
		return;
	}
	my $client = $request->client();
	if (!defined $client) { $request->setStatusNeedsClient(); return; }

	if (my $unavailableToken = _playHistoryUnavailableToken()) {
		_jivePlayHistoryUnavailable($request, $unavailableToken);
		return;
	}

	my $type = _getRequestParamVal($request, 'type');
	my $objectID = _getRequestParamVal($request, 'objectid');
	my $objectName = _getRequestParamVal($request, 'objectname');
	my $urlmd5 = _getRequestParamVal($request, 'urlmd5', 1);

	my $cnt = 0;

	# first entry: all players (no client filter)
	my $actionsAll = {
		go => {
			player => 0,
			cmd => ['alternativeplaycount', 'jiveplayhistoryitems', $type, $objectID, ''],
		},
	};
	$request->addResultLoop('item_loop', $cnt, 'type', 'redirect');
	$request->addResultLoop('item_loop', $cnt, 'actions', $actionsAll);
	$request->addResultLoop('item_loop', $cnt, 'text', string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_ALLPLAYERS'));
	$cnt++;

	# one entry per known player
	my $clientList = _getPlayHistoryClients();
	for my $entry (@{$clientList}) {
		my $actions = {
			go => {
				player => 0,
				cmd => ['alternativeplaycount', 'jiveplayhistoryitems', $type, $objectID, $entry->{id}],
			},
		};
		$request->addResultLoop('item_loop', $cnt, 'type', 'redirect');
		$request->addResultLoop('item_loop', $cnt, 'actions', $actions);
		$request->addResultLoop('item_loop', $cnt, 'text', $entry->{name});
		$cnt++;
	}

	$request->addResult('window', {menustyle => 'album'});
	$request->addResult('offset', 0);
	$request->addResult('count', $cnt);

	$request->setStatusDone();
}

sub _jivePlayHistoryItems {
	my $request = shift;

	if ($request->isNotCommand([['alternativeplaycount'], ['jiveplayhistoryitems']])) {
		$request->setStatusBadDispatch();
		return;
	}
	my $client = $request->client();
	if (!defined $client) { $request->setStatusNeedsClient(); return; }

	if (my $unavailableToken = _playHistoryUnavailableToken()) {
		_jivePlayHistoryUnavailable($request, $unavailableToken);
		return;
	}

	my $type = _getRequestParamVal($request, 'type');
	my $clientID = _getRequestParamVal($request, 'clientid', 1);
	my $objectID = _getRequestParamVal($request, 'objectid', 1);
	my $limit = $prefs->get('playhistory_maxdisplayitems');
	my $periodInfo = ($type eq 'all') ? _parsePlayHistoryPeriod($request->getParam('period')) : undef;

	require Plugins::AlternativePlayCount::Storage;
	my $total = 0;
	my $history = Plugins::AlternativePlayCount::Storage->getPlayHistory({
		type => $type,
		id => $objectID,
		client_id => ($clientID && $clientID ne '' ? $clientID : undef),
		limit => $limit,
		from => ($periodInfo ? $periodInfo->{from} : undef),
		to => ($periodInfo ? $periodInfo->{to} : undef),
		total_ref => ($type eq 'all' ? \$total : undef),
	});

	# grouping only applies to the list of all plays, groupid opens a single group
	my $groupBy = ($type eq 'all') ? _getPlayHistoryGroupMode() : 'none';
	my $groupID = $request->getParam('groupid');
	my $inGroup = ($groupBy ne 'none' && defined $groupID && $groupID =~ /^\d+$/) ? 1 : 0;
	if ($inGroup) {
		$history = _getPlayHistoryGroupRows($history, $groupBy, $groupID);
	} elsif ($groupBy ne 'none') {
		$history = _applyPlayHistoryGrouping($history, $groupBy, {});
	}

	my $cnt = 0;
	my $groupTitle;
	if (scalar(@{$history}) > 0) {
		my $dbh = Slim::Schema->dbh;
		my $sepChar = HTML::Entities::decode_entities('&#x2022;');

		# build client name lookup for display in line 3
		my $clientList = _getPlayHistoryClients();
		my %clientNames = map { $_->{id} => ($_->{displayname} // $_->{name}) } @{$clientList};

		my $sth = $dbh->prepare_cached('SELECT tracks.title, tracks.id, albums.title, albums.artwork, albums.compilation, ifnull(tracks_persistent.rating, 0), albums.id FROM tracks JOIN albums ON tracks.album = albums.id LEFT JOIN tracks_persistent ON tracks_persistent.urlmd5 = tracks.urlmd5 WHERE tracks.urlmd5 = ? LIMIT 1');
		my $sth_artist = $dbh->prepare_cached('SELECT contributors.name, contributors.id FROM contributor_track JOIN contributors ON contributor_track.contributor = contributors.id WHERE contributor_track.track = ? AND contributor_track.role = ? LIMIT 1');
		my $sth_albumartist = $dbh->prepare_cached('SELECT contributors.name, contributors.id FROM albums JOIN contributors ON albums.contributor = contributors.id WHERE albums.id = ? LIMIT 1');

		my $showRawRatingVal = $prefs->get('playhistory_showrawrating');
		my $showUnknownPlayerClientID = $prefs->get('playhistory_jiveshownonameclientid');

		# first row switches the grouping mode and refreshes the list
		if ($type eq 'all' && !$inGroup) {
			my $modeToken = ($groupBy eq 'album') ? 'PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_GROUPMODE_ALBUM' : ($groupBy eq 'artist') ? 'PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_GROUPMODE_ARTIST' : 'PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_GROUPMODE_NONE';
			$request->addResultLoop('item_loop', $cnt, 'icon', 'plugins/AlternativePlayCount/html/images/apc_icon_svg.png');
			$request->addResultLoop('item_loop', $cnt, 'actions', {
				do => { player => 0, cmd => ['alternativeplaycount', 'jiveplayhistorygroupmode'] },
			});
			$request->addResultLoop('item_loop', $cnt, 'nextWindow', 'refresh');
			$request->addResultLoop('item_loop', $cnt, 'text', sprintf(string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_GROUPBYROW'), string($modeToken)));
			$cnt++;
			$cnt = _addPlayHistoryBrowseRow($request, $cnt, $clientID, $periodInfo, $limit, $total) if $total > $limit;
		}

		foreach my $entry (@{$history}) {
			my ($title, $trackID, $album, $artworkid, $compilation, $currentRating, $albumID);
			eval {
				$sth->execute($entry->{urlmd5});
				($title, $trackID, $album, $artworkid, $compilation, $currentRating, $albumID) = $sth->fetchrow_array();
			};
			if ($@) { $log->error("SQL error: $@"); }

			my $inLibrary = defined $trackID;
			next if !$inLibrary && !$prefs->get('playhistory_showinvalidtracks');

			# artist fallback: role 1 -> role 6 -> role 5
			my ($artist, $artistID) = $inLibrary ? _getTrackArtist($sth_artist, $trackID) : ('');

			# title of the group window (single line)
			if ($inGroup && !defined $groupTitle) {
				my $titleName = ($groupBy eq 'album') ? $album : $artist;
				$groupTitle = Slim::Utils::Unicode::utf8decode(trimStringLength($titleName, 60), 'utf8') if defined $titleName && $titleName ne '';
			}

			# group header: one row for the whole run, opens the run on select
			if ($entry->{grouphead}) {
				my $headName = $entry->{groupmarker} . ' ' . Slim::Utils::Unicode::utf8decode(trimStringLength(($groupBy eq 'album' ? $album : $artist) // '', 59 - length($entry->{groupmarker})), 'utf8');
				my $headStats = sprintf(string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_GROUPPLAYS'), $entry->{groupcount}) . ' ' . $sepChar . ' ' . _formatPlayHistoryRange($entry->{played}, $entry->{groupoldest});
				if (!$clientID || $clientID eq '') {
					my $pname = $clientNames{$entry->{client_id}};
					my $isUnknown = !defined $pname || $pname =~ /^\Q@{[string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_UNKNOWNPLAYER')]}\E/;
					$headStats .= ' ' . $sepChar . ' ' . ($isUnknown ? string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_UNKNOWNPLAYER') . ($showUnknownPlayerClientID ? ' (' . ($entry->{client_id} // '') . ')' : '') : $pname);
				}
				my $headArtist = $artist;
				if ($groupBy eq 'album' && $albumID) {
					my ($albumArtist) = _getAlbumArtist($sth_albumartist, $albumID);
					$headArtist = $albumArtist if defined $albumArtist && $albumArtist ne '';
				}
				my $headLine2 = $headStats;
				if ($groupBy eq 'album' && $headArtist) {
					my $headExtraLength = $prefs->get('playhistory_jiveextralinelength') - length($headStats) - 3;
					my $artistLength = ($headExtraLength > 0) ? $headExtraLength : 0;
					$headLine2 = trimStringLength(Slim::Utils::Unicode::utf8decode($headArtist, 'utf8'), $artistLength) . ' ' . $sepChar . ' ' . $headStats;
				}
				$request->addResultLoop('item_loop', $cnt, 'icon', $artworkid ? '/music/' . $artworkid . '/cover?_=' . $cnt : 'plugins/AlternativePlayCount/html/images/coverplaceholder.png');
				$request->addResultLoop('item_loop', $cnt, 'type', 'redirect');

				my $headActions = {
					go => { player => 0, cmd => ['alternativeplaycount', 'jiveplayhistoryitems', 'all', '', ($clientID // ''), 'groupid:' . $entry->{groupid}, ($periodInfo ? 'period:' . $periodInfo->{period} : ())] },
				};
				# more: the core album / artist context menu
				if ($groupBy eq 'album' && $albumID) {
					$headActions->{more} = {player => 0, cmd => ['albuminfo', 'items'], params => {menu => 1, album_id => $albumID}};
				} elsif ($groupBy eq 'artist' && $artistID) {
					$headActions->{more} = {player => 0, cmd => ['artistinfo', 'items'], params => {menu => 1, artist_id => $artistID}};
				}
				$request->addResultLoop('item_loop', $cnt, 'actions', $headActions);

				$request->addResultLoop('item_loop', $cnt, 'text', $headName . "\n" . $headLine2);
				$cnt++;
				next;
			}

			# line 1
			my $ratingStars = ($inLibrary && $currentRating && $currentRating > 0) ? getAppendedRatingText($currentRating) : '';
			$title = Slim::Utils::Unicode::utf8decode(trimStringLength($title // $entry->{url}, 60 - length($ratingStars)), 'utf8');
			my $line1 = $title . $ratingStars;

			# stats: date • hist.rating (always) • player (name if found, else id)
			my $jiveExtraLineLength = $prefs->get('playhistory_jiveextralinelength');
			my $playedFormatted = Slim::Utils::DateTime::shortDateF($entry->{played}) . ' ' . strftime('%H:%M', localtime($entry->{played}));
			my $rawRating = $entry->{rating} // 0;
			my $histRatingStr = string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_RATINGATPLAY') . ': ' . ($rawRating > 0 ? formatRatingForDisplay($rawRating, $showRawRatingVal) : 0);
			my $stats = $playedFormatted . ' ' . $sepChar . ' ' . $histRatingStr;
			if (!$clientID || $clientID eq '') {
				my $pname = $clientNames{$entry->{client_id}};
				my $isUnknown = !defined $pname || $pname =~ /^\Q@{[string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_UNKNOWNPLAYER')]}\E/;
				my $playerStr = $isUnknown
					? (string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_UNKNOWNPLAYER') . ($showUnknownPlayerClientID ? ' (' . ($entry->{client_id} // '') . ')' : ''))
					: $pname;
				$stats .= ' ' . $sepChar . ' ' . $playerStr;
			}

			# line 2 depends on type and compilation flag
			my $line2;
			if (!$inLibrary || $type eq 'track') {
				$line2 = $stats;
			} elsif ($inGroup) {
				# group window: the group title is in the header, so line 2 shows the other name
				my $contextStr = Slim::Utils::Unicode::utf8decode(($groupBy eq 'album' ? $artist : $album) // '', 'utf8');
				my $contextLength = (($jiveExtraLineLength - length($stats) - 3) > 0) ? ($jiveExtraLineLength - length($stats) - 3) : 0;
				$line2 = ($contextStr ne '' ? trimStringLength($contextStr, $contextLength) . ' ' . $sepChar . ' ' : '') . $stats;
			} elsif ($type eq 'album') {
				if ($compilation) {
					# compilation: show artist • stats
					my $artistStr = Slim::Utils::Unicode::utf8decode($artist // '', 'utf8');
					my $artistLength = (($jiveExtraLineLength - length($stats) - 3) > 0) ? ($jiveExtraLineLength - length($stats) - 3) : 0;
					my $artistPart = $artistStr ? trimStringLength($artistStr, $artistLength) . ' ' . $sepChar . ' ' : '';
					$line2 = $artistPart . $stats;
				} else {
					$line2 = $stats;
				}
			} elsif ($type eq 'artist') {
				my $albumStr = Slim::Utils::Unicode::utf8decode(trimStringLength($album // '', 80), 'utf8');
				my $albumLength = (($jiveExtraLineLength - length($stats) - 3) > 0) ? ($jiveExtraLineLength - length($stats) - 3) : 0;
				my $albumPart = $albumStr ? trimStringLength($albumStr, $albumLength) . ' ' . $sepChar . ' ' : '';
				$line2 = $albumPart . $stats;
			} else {
				# type 'all': artist • album • stats
				my $artistStr = Slim::Utils::Unicode::utf8decode($artist // '', 'utf8');
				my $albumStr = Slim::Utils::Unicode::utf8decode($album // '', 'utf8');
				my $contextStr = '';
				if ($artistStr && $albumStr) {
					my $contextLength = (($jiveExtraLineLength - length($stats) - 6) > 0) ? ($jiveExtraLineLength - length($stats) - 6) : 0;
					my $artistLength = int($contextLength / 2);
					my $albumLength = $contextLength - $artistLength;
					$contextStr = trimStringLength($artistStr, $artistLength) . ' ' . $sepChar . ' ' . trimStringLength($albumStr, $albumLength) . ' ' . $sepChar . ' ';
				} elsif ($artistStr) {
					my $artistLength = (($jiveExtraLineLength - length($stats) - 3) > 0) ? ($jiveExtraLineLength - length($stats) - 3) : 0;
					$contextStr = trimStringLength($artistStr, $artistLength) . ' ' . $sepChar . ' ';
				}
				$line2 = $contextStr . $stats;
			}


			# artwork
			if ($inLibrary) {
				if ($artworkid) {
					# appending $cnt as cache-buster, forces Material to treat each icon URL as unique -_-
					$request->addResultLoop('item_loop', $cnt, 'icon', '/music/' . $artworkid . '/cover?_=' . $cnt);
				} else {
					$request->addResultLoop('item_loop', $cnt, 'icon', 'plugins/AlternativePlayCount/html/images/coverplaceholder.png');
				}
			} else {
				$request->addResultLoop('item_loop', $cnt, 'icon', 'plugins/AlternativePlayCount/html/images/coverplaceholder_invalid.png');
			}

			$request->addResultLoop('item_loop', $cnt, 'type', 'redirect');
			$request->addResultLoop('item_loop', $cnt, 'actions', {
				go => { player => 0, cmd => ['alternativeplaycount', 'jiveplayhistoryactions', $type, $inLibrary ? $trackID : 'invalid'] },
			});

			$request->addResultLoop('item_loop', $cnt, 'text', $line1 . "\n" . $line2);
			$cnt++;
		}
		$sth->finish();
		$sth_artist->finish();
		$sth_albumartist->finish();

	} elsif (_isMaterialCaller($request)) {
		$request->addResultLoop('item_loop', 0, 'type', 'text');
		$request->addResultLoop('item_loop', 0, 'style', 'itemNoAction');
		$request->addResultLoop('item_loop', 0, 'text', string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_NOENTRIES'));
		$cnt = 1;
	}

	my $window = $inGroup ? {menustyle => 'album', windowStyle => 'icon_list', ($groupTitle ? (text => $groupTitle) : ())} : {menustyle => 'album', titleStyle => 'mymusic', windowStyle => 'icon_list', ($periodInfo ? (text => _formatPlayHistoryTitle(_formatPlayHistoryPeriod($periodInfo), $clientID)) : ())};
	$window->{textarea} = string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_NOENTRIES') if !$cnt && !_isMaterialCaller($request);
	$request->addResult('window', $window);
	$request->addResult('offset', 0);
	$request->addResult('count', $cnt);

	$request->setStatusDone();
}

sub _addPlayHistoryBrowseRow {
	# entry row of the date navigation, a single day cannot be split further
	my ($request, $cnt, $clientID, $periodInfo, $limit, $total) = @_;
	my $newestText = sprintf(string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_NEWESTOF'), $limit, $total);
	if ($periodInfo && $periodInfo->{level} eq 'day') {
		$request->addResultLoop('item_loop', $cnt, 'type', 'text');
		$request->addResultLoop('item_loop', $cnt, 'style', 'itemNoAction');
		$request->addResultLoop('item_loop', $cnt, 'text', $newestText);
		return $cnt + 1;
	}
	$request->addResultLoop('item_loop', $cnt, 'icon', 'plugins/AlternativePlayCount/html/images/apc_icon_svg.png');
	$request->addResultLoop('item_loop', $cnt, 'type', 'redirect');
	$request->addResultLoop('item_loop', $cnt, 'actions', {
		go => { player => 0, cmd => ['alternativeplaycount', 'jiveplayhistorydates', ($clientID // ''), ($periodInfo ? 'period:' . $periodInfo->{period} : ())] },
	});
	$request->addResultLoop('item_loop', $cnt, 'text', string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_BROWSEBYDATE') . "\n" . $newestText);
	return $cnt + 1;
}

sub _jivePlayHistoryDates {
	my $request = shift;

	if ($request->isNotCommand([['alternativeplaycount'], ['jiveplayhistorydates']])) {
		$request->setStatusBadDispatch();
		return;
	}
	my $client = $request->client();
	if (!defined $client) { $request->setStatusNeedsClient(); return; }

	if (my $unavailableToken = _playHistoryUnavailableToken()) {
		_jivePlayHistoryUnavailable($request, $unavailableToken);
		return;
	}

	my $clientID = _getRequestParamVal($request, 'clientid', 1);
	$clientID = undef if defined $clientID && $clientID eq '';
	my $periodInfo = _parsePlayHistoryPeriod($request->getParam('period'));
	my $limit = $prefs->get('playhistory_maxdisplayitems');
	my $result = _getPlayHistoryPeriodEntries($periodInfo ? $periodInfo->{period} : undef, $clientID);

	my $cnt = 0;
	my $title = string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_BROWSEBYDATE');
	if ($result && scalar(@{$result->{entries}})) {
		$title = _formatPlayHistoryPeriod($result->{info}) if $result->{info};
		foreach my $entry (@{$result->{entries}}) {
			my $cmd = ($entry->{level} eq 'day' || $entry->{count} <= $limit)
				? ['alternativeplaycount', 'jiveplayhistoryitems', 'all', '', ($clientID // ''), 'period:' . $entry->{period}]
				: ['alternativeplaycount', 'jiveplayhistorydates', ($clientID // ''), 'period:' . $entry->{period}];
			$request->addResultLoop('item_loop', $cnt, 'icon', 'plugins/AlternativePlayCount/html/images/apc_icon_svg.png');
			$request->addResultLoop('item_loop', $cnt, 'type', 'redirect');
			$request->addResultLoop('item_loop', $cnt, 'actions', {
				go => { player => 0, cmd => $cmd },
			});
			$request->addResultLoop('item_loop', $cnt, 'text', $entry->{label} . "\n" . _formatPlayHistoryPeriodInfo($entry));
			$cnt++;
		}
	} elsif (_isMaterialCaller($request)) {
		$request->addResultLoop('item_loop', 0, 'type', 'text');
		$request->addResultLoop('item_loop', 0, 'style', 'itemNoAction');
		$request->addResultLoop('item_loop', 0, 'text', string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_NOENTRIES'));
		$cnt = 1;
	}

	my $window = {menustyle => 'album', windowStyle => 'icon_list', text => _formatPlayHistoryTitle($title, $clientID)};
	$window->{textarea} = string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_NOENTRIES') if !$cnt && !_isMaterialCaller($request);
	$request->addResult('window', $window);
	$request->addResult('offset', 0);
	$request->addResult('count', $cnt);

	$request->setStatusDone();
}

sub _setPlayHistoryBrowseParams {
	# fills the web params with the child periods, false if there is nothing to browse
	my ($params, $periodInfo, $clientID, $limit) = @_;
	my $result = _getPlayHistoryPeriodEntries($periodInfo ? $periodInfo->{period} : undef, $clientID);
	return 0 if !$result || !scalar(@{$result->{entries}});
	foreach my $entry (@{$result->{entries}}) {
		my $browseDeeper = ($entry->{level} ne 'day' && $entry->{count} > $limit);
		$entry->{linkparams} = ($browseDeeper ? 'browse=1&amp;' : '') . 'period=' . $entry->{period};
		$entry->{plays} = _formatPlayHistoryPlays($entry->{count});
	}
	$params->{periodentries} = $result->{entries};
	$params->{periodcrumbs} = _getPlayHistoryPeriodCrumbs($result->{info} ? $result->{info}->{period} : undef, 1);
	$params->{historyitems} = undef;
	$params->{itemcount} = 0;
	return 1;
}

sub _parsePlayHistoryPeriod {
	# 'YYYY', 'YYYY-MM' or 'YYYY-MM-DD' to a hash with level and epoch range (end exclusive), undef if invalid
	my $period = shift;
	return unless defined $period && $period =~ /^(\d{4})(?:-(\d{2})(?:-(\d{2}))?)?$/;
	my ($year, $month, $day) = ($1, $2, $3);
	return if $year < 1971 || $year > 2100;
	return if defined $month && ($month < 1 || $month > 12);
	return if defined $day && ($day < 1 || $day > 31);

	my ($level, $format, $from, $to);
	if (defined $day) {
		($level, $format) = ('day', '%Y-%m-%d');
		$from = mktime(0, 0, 0, $day, $month - 1, $year - 1900);
		$to = mktime(0, 0, 0, $day + 1, $month - 1, $year - 1900);
	} elsif (defined $month) {
		($level, $format) = ('month', '%Y-%m');
		$from = mktime(0, 0, 0, 1, $month - 1, $year - 1900);
		$to = mktime(0, 0, 0, 1, $month, $year - 1900);
	} else {
		($level, $format) = ('year', '%Y');
		$from = mktime(0, 0, 0, 1, 0, $year - 1900);
		$to = mktime(0, 0, 0, 1, 0, $year - 1899);
	}
	return unless defined $from && defined $to;
	# rejects dates that do not exist, like 2026-11-31
	return unless strftime($format, localtime($from)) eq $period;
	return {period => $period, level => $level, from => $from, to => $to};
}

sub _formatPlayHistoryPeriod {
	# label of a period, the month name is localized and every label stands on its own
	my $info = shift;
	return Slim::Utils::DateTime::longDateF($info->{from}, '%B %Y') if $info->{level} eq 'month';
	return $info->{period};
}

sub _formatPlayHistoryPlays {
	my $count = shift;
	return ($count == 1) ? string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_ONEPLAY') : sprintf(string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_GROUPPLAYS'), $count);
}

sub _formatPlayHistoryTitle {
	# window title, with the player name if the list is filtered by player
	my ($title, $clientID) = @_;
	return $title if !defined $clientID || $clientID eq '';
	my ($client) = grep { $_->{id} eq $clientID } @{_getPlayHistoryClients()};
	return $title . ' ' . HTML::Entities::decode_entities('&#x2022;') . ' ' . ($client ? ($client->{displayname} // $client->{name}) : $clientID);
}

sub _formatPlayHistoryPeriodInfo {
	# second line of a period entry: weekday (days only) and number of plays
	my $entry = shift;
	my $plays = _formatPlayHistoryPlays($entry->{count});
	return $plays if !$entry->{weekday};
	return $entry->{weekday} . ' ' . HTML::Entities::decode_entities('&#x2022;') . ' ' . $plays;
}

sub _getPlayHistoryPeriodEntries {
	# child periods of $period (the whole history if undef) with their play counts, a level with a single entry is skipped
	my ($period, $clientID) = @_;
	my $info = defined $period ? _parsePlayHistoryPeriod($period) : undef;
	return if defined $period && !$info;

	require Plugins::AlternativePlayCount::Storage;
	while (1) {
		return if $info && $info->{level} eq 'day';
		my $level = !$info ? 'year' : ($info->{level} eq 'year') ? 'month' : 'day';
		my $rows = Plugins::AlternativePlayCount::Storage->getPlayHistoryPeriods({
			level => $level,
			from => ($info ? $info->{from} : undef),
			to => ($info ? $info->{to} : undef),
			client_id => $clientID,
		});
		return if !scalar(@{$rows});
		if (scalar(@{$rows}) == 1 && $level ne 'day') {
			$info = _parsePlayHistoryPeriod($rows->[0]->{period});
			return if !$info;
			next;
		}
		my @entries;
		foreach my $row (@{$rows}) {
			my $child = _parsePlayHistoryPeriod($row->{period}) or next;
			push @entries, {
				period => $child->{period},
				level => $level,
				label => _formatPlayHistoryPeriod($child),
				weekday => ($level eq 'day') ? Slim::Utils::DateTime::shortDateF($child->{from}, '%a') : '',
				count => $row->{count},
			};
		}
		return {info => $info, entries => \@entries};
	}
}

sub _getPlayHistoryPeriodCrumbs {
	# crumbs of the web page, the last one is the current page and not a link
	my ($period, $browseTop) = @_;
	my @crumbs;
	if (defined $period) {
		foreach my $len (4, 7, 10) {
			next if length($period) < $len;
			my $info = _parsePlayHistoryPeriod(substr($period, 0, $len)) or next;
			push @crumbs, {label => _formatPlayHistoryPeriod($info), linkparams => 'browse=1&amp;period=' . $info->{period}};
		}
	} elsif ($browseTop) {
		push @crumbs, {label => string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_BROWSEBYDATE'), linkparams => ''};
	}
	return undef if !@crumbs;
	$crumbs[-1]->{current} = 1;
	unshift @crumbs, {label => string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_ALLPLAYS'), linkparams => ''};
	return \@crumbs;
}

sub registerPlayHistoryAllJiveMenu {
	my $class = shift;
	my @menuItems = (
		{
			text => 'PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_MENUITEM',
			weight => 85,
			id => 'apcplayhistory',
			menuIcon => 'plugins/AlternativePlayCount/html/images/apc_icon_svg.png',
			window => {titleStyle => 'mymusic', 'icon-id' => $class->_pluginDataFor('icon')},
			actions => {
				go => {
					cmd => ['alternativeplaycount', 'jiveplayhistoryall'],
				},
			},
			hide => 'ip3k',
		},
	);
	my @clients = Slim::Player::Client::clients();
	if (@clients) {
		Slim::Control::Jive::registerPluginMenu(\@menuItems, 'myMusic', $_) for @clients;
	} else {
		Slim::Control::Jive::registerPluginMenu(\@menuItems, 'myMusic');
	}
}

sub unregisterPlayHistoryAllJiveMenu {
	my @clients = Slim::Player::Client::clients();
	if (@clients) {
		Slim::Control::Jive::deleteMenuItem('apcplayhistory', $_) for @clients;
	} else {
		Slim::Control::Jive::deleteMenuItem('apcplayhistory');
	}
}

sub _jivePlayHistoryAll {
	my $request = shift;

	if ($request->isNotCommand([['alternativeplaycount'], ['jiveplayhistoryall']])) {
		$request->setStatusBadDispatch();
		return;
	}
	my $client = $request->client();
	if (!defined $client) { $request->setStatusNeedsClient(); return; }

	if (my $unavailableToken = _playHistoryUnavailableToken()) {
		_jivePlayHistoryUnavailable($request, $unavailableToken);
		return;
	}

	my $cnt = 0;
	my $actionsAll = {
		go => {
			player => 0,
			cmd => ['alternativeplaycount', 'jiveplayhistoryitems', 'all', '', ''],
		},
	};
	$request->addResultLoop('item_loop', $cnt, 'type', 'redirect');
	$request->addResultLoop('item_loop', $cnt, 'actions', $actionsAll);
	$request->addResultLoop('item_loop', $cnt, 'text', string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_ALLPLAYERS'));
	$cnt++;

	my $clientList = _getPlayHistoryClients();
	for my $entry (@{$clientList}) {
		my $actions = {
			go => {
				player => 0,
				cmd => ['alternativeplaycount', 'jiveplayhistoryitems', 'all', '', $entry->{id}],
			},
		};
		$request->addResultLoop('item_loop', $cnt, 'type', 'redirect');
		$request->addResultLoop('item_loop', $cnt, 'actions', $actions);
		$request->addResultLoop('item_loop', $cnt, 'text', $entry->{name});
		$cnt++;
	}

	$request->addResult('window', {menustyle => 'album'});
	$request->addResult('offset', 0);
	$request->addResult('count', $cnt);

	$request->setStatusDone();
}

sub _jivePlayHistoryActions {
	my $request = shift;

	if ($request->isNotCommand([['alternativeplaycount'], ['jiveplayhistoryactions']])) {
		$request->setStatusBadDispatch();
		return;
	}
	my $client = $request->client();
	if (!defined $client) { $request->setStatusNeedsClient(); return; }

	my $type = _getRequestParamVal($request, 'type');
	my $trackID = _getRequestParamVal($request, 'trackid');

	my $cnt = 0;

	if (!defined $trackID || $trackID eq 'invalid') {
		$request->addResultLoop('item_loop', $cnt, 'type', 'text');
		$request->addResultLoop('item_loop', $cnt, 'style', 'itemNoAction');
		$request->addResultLoop('item_loop', $cnt, 'text', string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_TRACK_INVALID'));
		$cnt = 1;
	} else {
		foreach my $item (
			[string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_PLAYNOW'), 'load'],
			[string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_PLAYNEXT'), 'insert'],
			[string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_APPEND'), 'add'],
		) {
			my $actions = {
				player => 0,
				go => { cmd => ['playlistcontrol', 'cmd:'.$item->[1], 'track_id:'.$trackID] },
				play => { cmd => ['playlistcontrol', 'cmd:'.$item->[1], 'track_id:'.$trackID] },
			};
			$request->addResultLoop('item_loop', $cnt, 'type', 'redirect');
			$request->addResultLoop('item_loop', $cnt, 'style', 'itemplay');
			$request->addResultLoop('item_loop', $cnt, 'nextWindow', 'parent');
			$request->addResultLoop('item_loop', $cnt, 'actions', $actions);
			$request->addResultLoop('item_loop', $cnt, 'text', $item->[0]);
			$cnt++;
		}

		# "More information" only when not called from track context menu
		if ($type ne 'track') {
			my $actions = {
				player => 0,
				go => {
					cmd => ['trackinfo', 'items'],
					params => { menu => 1, track_id => $trackID },
				},
			};
			$request->addResultLoop('item_loop', $cnt, 'actions', $actions);
			$request->addResultLoop('item_loop', $cnt, 'text', string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_MOREINFO'));
			$cnt++;
		}
	}

	$request->addResult('window', {menustyle => 'album'});
	$request->addResult('offset', 0);
	$request->addResult('count', $cnt);

	$request->setStatusDone();
}

sub _getAlbumArtist {
	my ($sth, $albumID) = @_;
	my ($name, $id);
	eval {
		$sth->execute($albumID);
		($name, $id) = $sth->fetchrow_array();
		$sth->finish();
	};
	if ($@) { $log->error("SQL error: $@"); }
	return ($name, $id // '');
}

sub _getTrackArtist {
	my ($sth, $trackID) = @_;
	for my $role (1, 6, 5) {
		my ($name, $id);
		eval {
			$sth->execute($trackID, $role);
			($name, $id) = $sth->fetchrow_array();
			$sth->finish();
		};
		if ($@) { $log->error("SQL error: $@"); }
		return ($name, $id // '') if $name && $name ne '';
	}
	return ('', '');
}

sub _getPlayHistoryGroupMode {
	my $mode = $prefs->get('playhistory_groupby') // 'none';
	return ($mode eq 'album' || $mode eq 'artist') ? $mode : 'none';
}

sub _getPlayHistoryGroupKeys {
	# grouping key per history row: album id or artist id, undef if not in library
	my ($history, $mode) = @_;
	my $dbh = Slim::Schema->dbh;
	my $sth = $dbh->prepare_cached('SELECT tracks.id, tracks.album FROM tracks WHERE tracks.urlmd5 = ? LIMIT 1');
	my $sth_artist = $dbh->prepare_cached('SELECT contributors.name, contributors.id FROM contributor_track JOIN contributors ON contributor_track.contributor = contributors.id WHERE contributor_track.track = ? AND contributor_track.role = ? LIMIT 1');
	my @keys;
	foreach my $entry (@{$history}) {
		my ($trackID, $albumID);
		eval {
			$sth->execute($entry->{urlmd5});
			($trackID, $albumID) = $sth->fetchrow_array();
			$sth->finish();
		};
		if ($@) { $log->error("SQL error: $@"); }
		my $key;
		if (defined $trackID) {
			if ($mode eq 'album') {
				$key = $albumID;
			} else {
				(undef, $key) = _getTrackArtist($sth_artist, $trackID);
			}
		}
		push @keys, (defined $key && $key ne '') ? $key : undef;
	}
	$sth->finish();
	$sth_artist->finish();
	return \@keys;
}

sub _findPlayHistoryRuns {
	# history is ordered newest first, runs are built per player
	my ($history, $mode) = @_;
	return [] if $mode ne 'album' && $mode ne 'artist';
	my $minSize = $prefs->get($mode eq 'album' ? 'playhistory_groupminalbum' : 'playhistory_groupminartist') || 3;

	my $keys = _getPlayHistoryGroupKeys($history, $mode);
	my (@runs, %open);
	foreach my $i (0 .. $#{$history}) {
		my $clientID = $history->[$i]->{client_id} // '';
		my $key = $keys->[$i];
		my $run = $open{$clientID};
		if ($run && defined $key && $run->{key} eq $key) {
			push @{$run->{idx}}, $i;
			next;
		}
		delete $open{$clientID};
		next if !defined $key;
		$run = {key => $key, idx => [$i]};
		$open{$clientID} = $run;
		push @runs, $run;
	}
	return [grep { scalar(@{$_->{idx}}) >= $minSize } @runs];
}

sub _applyPlayHistoryGrouping {
	# a run becomes one header row at the position of its newest play, optionally followed by its plays
	my ($history, $mode, $expand) = @_;
	my $runs = _findPlayHistoryRuns($history, $mode);
	return $history if !@{$runs};

	my (%runAt, %grouped);
	foreach my $run (@{$runs}) {
		$runAt{$run->{idx}->[0]} = $run;
		$grouped{$_} = 1 foreach @{$run->{idx}};
	}

	my @result;
	foreach my $i (0 .. $#{$history}) {
		my $run = $runAt{$i};
		if (!$run) {
			push @result, $history->[$i] if !$grouped{$i};
			next;
		}
		my $head = $history->[$i];
		my $isOpen = $expand->{$head->{id}} ? 1 : 0;
		push @result, {%{$head}, grouphead => 1, groupid => $head->{id}, groupcount => scalar(@{$run->{idx}}), groupmarker => '[' . scalar(@{$run->{idx}}) . 'x]', groupoldest => $history->[$run->{idx}->[-1]]->{played}, groupopen => $isOpen};
		next if !$isOpen;
		foreach my $j (@{$run->{idx}}) {
			push @result, {%{$history->[$j]}, groupchild => 1};
		}
	}
	return \@result;
}

sub _getPlayHistoryGroupRows {
	# the plays of the run whose newest play has the history id $groupID
	my ($history, $mode, $groupID) = @_;
	foreach my $run (@{_findPlayHistoryRuns($history, $mode)}) {
		return [@{$history}[@{$run->{idx}}]] if $history->[$run->{idx}->[0]]->{id} == $groupID;
	}
	return [];
}

sub _formatPlayHistoryRange {
	# oldest to newest play of a group, same-day dates are shown once
	my ($newest, $oldest) = @_;
	my $newestDate = Slim::Utils::DateTime::shortDateF($newest);
	my $oldestDate = Slim::Utils::DateTime::shortDateF($oldest);
	my $newestTime = strftime('%H:%M', localtime($newest));
	my $oldestTime = strftime('%H:%M', localtime($oldest));
	return $newestDate . ' ' . $newestTime if $newestDate eq $oldestDate && $newestTime eq $oldestTime;
	return $oldestDate . ' ' . $oldestTime . '-' . $newestTime if $newestDate eq $oldestDate;
	return $oldestDate . ' ' . $oldestTime . ' - ' . $newestDate . ' ' . $newestTime;
}

sub _jivePlayHistoryGroupMode {
	# cycles the grouping mode: none -> album -> artist
	my $request = shift;

	if ($request->isNotCommand([['alternativeplaycount'], ['jiveplayhistorygroupmode']])) {
		$request->setStatusBadDispatch();
		return;
	}
	my @modes = ('none', 'album', 'artist');
	my $current = _getPlayHistoryGroupMode();
	my ($index) = grep { $modes[$_] eq $current } 0 .. $#modes;
	$prefs->set('playhistory_groupby', $modes[(($index // 0) + 1) % scalar(@modes)]);

	$request->setStatusDone();
}

sub _getPlayerNameMap {
	my %map;
	for my $playerClient (Slim::Player::Client::clients()) {
		my $pname = $playerClient->name();
		$map{$playerClient->id()} = {name => (defined($pname) ? $pname : ''), active => 1};
	}
	return \%map;
}

sub _resolvePlayerName {
	my ($nameMap, $id) = @_;
	return '' unless defined($id) && $id ne '';
	if (!$nameMap->{$id}) {
		my $storedName = Plugins::AlternativePlayCount::Storage->getPlayerName($id);
		$nameMap->{$id} = {name => (defined($storedName) ? $storedName : ''), active => 0};
	}
	return $nameMap->{$id}->{name};
}

sub _playHistoryPlayersQuery {
	my $request = shift;

	if (!$request->isQuery([['alternativeplaycount'],['playhistoryplayers']])) {
		$log->warn('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}

	return if _apiGuard($request, 'count', 1, 0);

	require Plugins::AlternativePlayCount::Storage;
	my $nameMap = _getPlayerNameMap();
	my %ids = map {$_ => 1} (@{Plugins::AlternativePlayCount::Storage->getDistinctClients()}, keys %{$nameMap});

	my $cnt = 0;
	for my $id (sort keys %ids) {
		my $pname = _resolvePlayerName($nameMap, $id);
		$request->addResultLoop('players_loop', $cnt, 'id', $id);
		$request->addResultLoop('players_loop', $cnt, 'name', $pname);
		$request->addResultLoop('players_loop', $cnt, 'active', $nameMap->{$id}->{active});
		$cnt++;
	}

	$request->addResult('count', $cnt);
	$request->setStatusDone();
}

sub _playHistoryQuery {
	my $request = shift;

	if (!$request->isQuery([['alternativeplaycount'],['playhistory']])) {
		$log->warn('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}

	return if _apiGuard($request, 'count', 1, 1);

	my $type = lc($request->getParam('type') // 'all');
	my $roles = lc($request->getParam('roles') // 'artist');
	my $clientID = $request->getParam('client_id');
	my $start = $request->getParam('start') // 0;
	my $perPage = $request->getParam('itemsPerResponse') // 50;
	$clientID = undef if defined($clientID) && $clientID eq '';

	if ($type !~ /^(?:track|album|artist|all)$/ || $roles !~ /^(?:artist|all)$/ || $start !~ /^\d+$/ || $perPage !~ /^\d+$/ || (defined($clientID) && length($clientID) > 40)) {
		$log->warn('playhistory: invalid parameters');
		$request->setStatusBadParams();
		return;
	}
	$perPage = 1 if $perPage < 1;
	$perPage = 500 if $perPage > 500;

	my $id;
	if ($type eq 'track') {
		my $trackIDParam = $request->getParam('track_id');
		my $urlmd5Param = $request->getParam('urlmd5');
		if (defined($trackIDParam) && $trackIDParam =~ /^\d+$/) {
			my $track = Slim::Schema->find('Track', $trackIDParam);
			$id = $track->urlmd5 if $track;
		} elsif (defined($urlmd5Param) && $urlmd5Param =~ /^[a-f0-9]{32}$/i) {
			$id = lc($urlmd5Param);
		}
	} elsif ($type ne 'all') {
		$id = $request->getParam('id') // $request->getParam($type.'_id');
		undef $id unless defined($id) && $id =~ /^\d+$/;
	}
	if ($type ne 'all' && !$id) {
		$log->warn('playhistory: missing or invalid object id');
		$request->setStatusBadParams();
		return;
	}

	require Plugins::AlternativePlayCount::Storage;
	if (!Plugins::AlternativePlayCount::Storage::dbh()) {
		$request->addResult('playhistory_enabled', 0);
		$request->addResult('count', 0);
		$request->setStatusDone();
		return;
	}
	if (($type eq 'album' || $type eq 'artist') && !Plugins::AlternativePlayCount::Storage->isLibraryAttached()) {
		$request->addResult('library_unavailable', 1);
		$request->addResult('count', 0);
		$request->setStatusDone();
		return;
	}

	my $total = 0;
	my $history = Plugins::AlternativePlayCount::Storage->getPlayHistory({
		type => $type,
		id => $id,
		client_id => $clientID,
		roles => $roles,
		limit => $perPage + 0,
		offset => $start + 0,
		total_ref => \$total,
	});

	my $dbh = Slim::Schema->dbh;
	my $sth = $dbh->prepare_cached('SELECT tracks.title, tracks.id, albums.title, albums.id FROM tracks JOIN albums ON tracks.album = albums.id WHERE tracks.urlmd5 = ? LIMIT 1');
	my $sth_artist = $dbh->prepare_cached('SELECT contributors.name, contributors.id FROM contributor_track JOIN contributors ON contributor_track.contributor = contributors.id WHERE contributor_track.track = ? AND contributor_track.role = ? LIMIT 1');
	my $nameMap = _getPlayerNameMap();

	my $cnt = 0;
	foreach my $entry (@{$history}) {
		my ($title, $trackID, $album, $albumID);
		eval {
			$sth->execute($entry->{urlmd5});
			($title, $trackID, $album, $albumID) = $sth->fetchrow_array();
			$sth->finish();
		};
		if ($@) { $log->error("SQL error: $@"); }

		my ($artistName, $artistID) = defined($trackID) ? _getTrackArtist($sth_artist, $trackID) : ('', '');

		my %row = (
			played => $entry->{played},
			rating => $entry->{rating} // 0,
			client_id => $entry->{client_id} // '',
			player_name => _resolvePlayerName($nameMap, $entry->{client_id}),
			remote => $entry->{remote} ? 1 : 0,
			urlmd5 => $entry->{urlmd5} // '',
			url => $entry->{url} // '',
			in_library => (defined $trackID ? 1 : 0),
			track_id => $trackID // '',
			title => (defined $title ? Slim::Utils::Unicode::utf8decode($title, 'utf8') : ''),
			album => (defined $album ? Slim::Utils::Unicode::utf8decode($album, 'utf8') : ''),
			album_id => $albumID // '',
			artist => Slim::Utils::Unicode::utf8decode($artistName, 'utf8'),
			artist_id => $artistID,
		);
		$request->addResultLoop('history_loop', $cnt, $_, $row{$_}) foreach keys %row;
		$cnt++;
	}

	$request->addResult('count', $total);
	$request->addResult('offset', $start + 0);
	$request->setStatusDone();
}

sub _getPlayHistoryClients {
	require Plugins::AlternativePlayCount::Storage;
	my $historicIDs = Plugins::AlternativePlayCount::Storage->getDistinctClients();

	# active players (name = undef if no name)
	my %activeClients;
	for my $playerClient (Slim::Player::Client::clients()) {
		my $pname = $playerClient->name();
		$activeClients{$playerClient->id()} = ($pname && $pname ne '') ? $pname : undef;
	}

	# collect all IDs (hist. + active)
	my %allIDs;
	$allIDs{$_} = 1 for @{$historicIDs};
	$allIDs{$_} = 1 for keys %activeClients;

	my (@named, @unnamed, @unknown);
	for my $id (keys %allIDs) {
		if (exists $activeClients{$id} && defined $activeClients{$id}) {
			push @named, {id => $id, name => $activeClients{$id} . ' (' . $id . ')', displayname => $activeClients{$id}};
		} elsif (exists $activeClients{$id}) {
			push @unnamed, {id => $id, name => string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_UNNAMEDPLAYER') . ' (' . $id . ')', displayname => string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_UNNAMEDPLAYER') . ' (' . $id . ')'};
		} else {
			my $storedName = Plugins::AlternativePlayCount::Storage->getPlayerName($id);
			if ($storedName && $storedName ne '') {
				push @named, {id => $id, name => $storedName . ' (' . $id . ')', displayname => $storedName};
			} else {
				push @unknown, {id => $id, name => string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_UNKNOWNPLAYER') . ' (' . $id . ')', displayname => string('PLUGIN_ALTERNATIVEPLAYCOUNT_PLAYHISTORY_UNKNOWNPLAYER') . ' (' . $id . ')'};
			}
		}
	}

	my @sorted = (
		(sort { $a->{name} cmp $b->{name} } @named),
		(sort { $a->{id} cmp $b->{id} } @unnamed),
		(sort { $a->{id} cmp $b->{id} } @unknown),
	);
	return \@sorted;
}

sub purgeInvalidPlayHistory {
	main::DEBUGLOG && $log->is_debug && $log->debug('Purging invalid play history entries');
	return unless $prefs->get('playhistory');
	my $apcdbh = Plugins::AlternativePlayCount::Storage::dbh();
	return unless $apcdbh;

	eval {
		my $sth = $apcdbh->prepare('DELETE FROM play_history WHERE play_history.urlmd5 NOT IN (SELECT urlmd5 FROM library.tracks WHERE urlmd5 IS NOT NULL) AND play_history.url NOT IN (SELECT url FROM library.tracks)');
		$sth->execute();
		my $deleted = $sth->rows;
		main::DEBUGLOG && $log->is_debug && $log->debug("Purged $deleted invalid play history entries");
		$sth->finish();
	};
	if ($@) { $log->error("Error purging invalid play history entries: $@"); }
}


## title formats

sub getTitleFormat {
	my $track = shift;
	my $titleFormatName = shift;
	my $returnVal = 0;

	# get local track if unblessed
	if ($track && !blessed($track)) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Track is not blessed');
		my $trackObj = Slim::Schema->find('Track', $track->{id});
		if (blessed($trackObj)) {
			$track = $trackObj;
		} else {
			my $trackURL = $track->{'url'};
			main::DEBUGLOG && $log->is_debug && $log->debug('Slim::Schema->find found no blessed track object for id. Trying to retrieve track object with url: '.Data::Dump::dump($trackURL));
			if (defined ($trackURL)) {
				if (Slim::Music::Info::isRemoteURL($trackURL) == 1) {
					# TODO: replace with Slim::Schema->libraryObjectForUrl($trackURL) once available in a stable LMS release
					$track = Slim::Schema->_retrieveTrack($trackURL);
					main::DEBUGLOG && $log->is_debug && $log->debug('Track is remote. Retrieved trackObj = '.Data::Dump::dump($track));
				} else {
					$track = Slim::Schema->rs('Track')->single({'url' => $trackURL});
					main::DEBUGLOG && $log->is_debug && $log->debug('Track is not remote. TrackObj for url = '.Data::Dump::dump($track));
				}
			} else {
				return '';
			}
		}
	}

	if ($track) {
		my $urlmd5 = $track->urlmd5;
		my $dbh = Slim::Schema->dbh;
		my $sth = $dbh->prepare("select ifnull(alternativeplaycount.$titleFormatName, 0) from alternativeplaycount where alternativeplaycount.urlmd5 = ?");
		eval {
			$sth->execute($urlmd5);
			$returnVal = $sth->fetchrow || 0;
			$sth->finish();
		};
		if ($@) {
			$log->error("Database error: $@");
		}
		main::DEBUGLOG && $log->is_debug && $log->debug("Title format: $titleFormatName --- Value: $returnVal");
	}
	return $returnVal;
}

sub addTitleFormat {
	my $titleformat = shift;
	my $titleFormats = $serverPrefs->get('titleFormat');
	foreach my $format (@{$titleFormats}) {
		if ($titleformat eq $format) {
			return;
		}
	}
	push @{$titleFormats}, $titleformat;
	$serverPrefs->set('titleFormat', $titleFormats);
}


## DB

sub initDatabase {
	my $skipRefresh = shift;
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug("Can't initialize table until library scan is completed");
		return;
	}
	my $started = time();
	my $dbh = Slim::Schema->dbh;
	my $sth = $dbh->table_info();
	my $tableExists;
	eval {
		while (my ($qual, $owner, $table, $type) = $sth->fetchrow_array()) {
			if ($table eq 'alternativeplaycount') {
				$tableExists = 1;
			}
		}
	};
	if ($@) {
		$log->error("Database error: $@\n");
	}
	$sth->finish();
	main::DEBUGLOG && $log->is_debug && $log->debug($tableExists ? 'APC table found.' : 'No APC table found.');

	# create APC table if it doesn't exist
	unless ($tableExists) {
		# create table
		main::DEBUGLOG && $log->is_debug && $log->debug('Creating table.');
		main::DEBUGLOG && $log->is_debug && $log->debug('Creating APC database table');
		eval { $dbh->do("create table if not exists persistentdb.alternativeplaycount (url text NOT NULL COLLATE NOCASE, playCount int(10), lastPlayed int(10), skipCount int(10), lastSkipped int(10), dynPSval int(10), remote bool default '0', urlmd5 char(32) not null default '0', musicbrainz_id varchar(40));") };
		if ($@) { $log->error("Database error: $@"); }

		# create indices
		main::DEBUGLOG && $log->is_debug && $log->debug('Creating indices.');
		eval { $dbh->do("create index if not exists persistentdb.cpurlIndex on alternativeplaycount (url);") };
		if ($@) { $log->error("Database error: $@"); }
		eval { $dbh->do("create index if not exists persistentdb.cpurlmd5Index on alternativeplaycount (urlmd5);") };
		if ($@) { $log->error("Database error: $@"); }

		populateAPCtable();
	}

	# pruning dead tracks / adding new tracks only makes sense after a real library rescan
	if ($skipRefresh) {
		setTimers();
	} else {
		refreshDatabase();
	}

	my $ended = time() - $started;
	main::DEBUGLOG && $log->is_debug && $log->debug('DB init completed after '.$ended.' seconds.');
}

sub _migrateAPCschema {
	my $migrationVersion = shift;
	my $dbh = Slim::Schema->dbh;

	my %existingColumns;
	eval {
		my $sth = $dbh->prepare("PRAGMA persistentdb.table_info(alternativeplaycount)");
		$sth->execute();
		while (my $row = $sth->fetchrow_hashref()) {
			$existingColumns{lc($row->{name})} = 1;
		}
		$sth->finish();
	};
	if ($@) {
		$log->error("APC schema migration: failed to read table_info: $@");
		return;
	}

	# table not yet created - initDatabase() will handle it with the full current schema
	return unless %existingColumns;

	my $fromVersion = $prefs->get('_version') || 0;
	main::DEBUGLOG && $log->is_debug && $log->debug("APC schema migration needed: v$fromVersion -> v$migrationVersion");

	# add new columns here, also: bump the single $prefs->migrate(N,...) call in initPrefs()
	if ($fromVersion < 1) {
		my %expectedColumns = (
			url => 'text NOT NULL COLLATE NOCASE',
			playcount => 'int(10)',
			lastplayed => 'int(10)',
			skipcount => 'int(10)',
			lastskipped => 'int(10)',
			dynpsval => 'int(10)',
			remote => "bool default '0'",
			urlmd5 => "char(32) not null default '0'",
			musicbrainz_id => 'varchar(40)',
		);

		for my $col (sort keys %expectedColumns) {
			unless ($existingColumns{$col}) {
				$log->warn("APC schema migration: adding missing column '$col'");
				eval {
					$dbh->do("ALTER TABLE persistentdb.alternativeplaycount ADD COLUMN $col $expectedColumns{$col}");
				};
				$log->error("APC schema migration: failed to add column '$col': $@") if $@;
			}
		}

		# Backfill remote flag for rows that were incorrectly stored as 0
		eval {
			$dbh->do("UPDATE alternativeplaycount SET remote = 1 WHERE alternativeplaycount.remote = 0 AND (alternativeplaycount.urlmd5 IN (SELECT urlmd5 FROM tracks WHERE remote = 1) OR alternativeplaycount.url IN (SELECT url FROM tracks WHERE remote = 1))");
		};
		$log->error("APC schema migration: failed to backfill remote: $@") if $@;
	}

	# remove rows for remote tracks without extid
	if ($fromVersion < 2) {
		eval {
			$dbh->do("DELETE FROM alternativeplaycount WHERE alternativeplaycount.urlmd5 IN (SELECT tracks.urlmd5 FROM tracks WHERE tracks.remote = 1 AND tracks.extid IS NULL) OR alternativeplaycount.url IN (SELECT tracks.url FROM tracks WHERE tracks.remote = 1 AND tracks.extid IS NULL)");
		};
		$log->error("APC schema migration: failed to remove non-library remote tracks: $@") if $@;
	}

	# de-duplicate rows sharing the same urlmd5, then enforce uniqueness going forward
	if ($fromVersion < 3) {
		my $dupSth = $dbh->prepare("SELECT urlmd5 FROM alternativeplaycount GROUP BY urlmd5 HAVING COUNT(*) > 1");
		my @dupUrlmd5s;
		eval {
			$dupSth->execute();
			while (my ($dupUrlmd5) = $dupSth->fetchrow_array()) {
				push(@dupUrlmd5s, $dupUrlmd5);
			}
		};
		$log->error("APC schema migration: failed to check for duplicate urlmd5 values: $@") if $@;
		$dupSth->finish();

		if (@dupUrlmd5s) {
			$log->warn("APC schema migration: found " . scalar(@dupUrlmd5s) . " duplicate urlmd5 value(s) in alternativeplaycount, cleaning up before adding a UNIQUE index");

			my $rowSth = $dbh->prepare_cached("SELECT rowid, playCount, skipCount, lastPlayed, lastSkipped FROM alternativeplaycount WHERE urlmd5 = ?");
			my $deleteSth = $dbh->prepare_cached("DELETE FROM alternativeplaycount WHERE rowid = ?");

			foreach my $dupUrlmd5 (@dupUrlmd5s) {
				eval {
					$rowSth->execute($dupUrlmd5);
					my $rows = $rowSth->fetchall_arrayref({});

					# normalize NULLs and precompute each row's most recent activity timestamp
					foreach my $row (@$rows) {
						$row->{'playCount'} ||= 0;
						$row->{'skipCount'} ||= 0;
						$row->{'lastActivity'} = (sort { $b <=> $a } (($row->{'lastPlayed'} || 0), ($row->{'lastSkipped'} || 0)))[0];
					}

					# keep the row with the highest playCount, then skipCount, then most recent activity
					my ($keeper, @losers) = sort {
						$b->{'playCount'} <=> $a->{'playCount'}
						|| $b->{'skipCount'} <=> $a->{'skipCount'}
						|| $b->{'lastActivity'} <=> $a->{'lastActivity'}
					} @$rows;

					foreach my $row (@losers) {
						main::DEBUGLOG && $log->is_debug && $log->debug("APC schema migration: dropping duplicate row (rowid $row->{'rowid'}) for urlmd5 $dupUrlmd5, keeping rowid $keeper->{'rowid'}");
						$deleteSth->execute($row->{'rowid'});
					}
				};
				$log->error("APC schema migration: failed to clean up duplicate urlmd5 $dupUrlmd5: $@") if $@;
			}

			$rowSth->finish();
			$deleteSth->finish();
			$log->warn("APC schema migration: duplicate cleanup complete.");
		}

		# musicbrainz_id must be compared case-insensitively because tagging tool can write MBIDs upper- or lowercase
		# To avoid mismatches in _relinkRenamedTracks let's rebuild the table with musicbrainz_id COLLATE NOCASE
		eval {
			$dbh->begin_work;
			$dbh->do("DROP TABLE IF EXISTS persistentdb.alternativeplaycount_v3new");
			$dbh->do("CREATE TABLE persistentdb.alternativeplaycount_v3new (
				url text NOT NULL COLLATE NOCASE,
				playCount int(10),
				lastPlayed int(10),
				skipCount int(10),
				lastSkipped int(10),
				dynPSval int(10),
				remote bool default '0',
				urlmd5 char(32) not null default '0',
				musicbrainz_id varchar(40) COLLATE NOCASE
			)");
			$dbh->do("INSERT INTO alternativeplaycount_v3new (url, playCount, lastPlayed, skipCount, lastSkipped, dynPSval, remote, urlmd5, musicbrainz_id)
				SELECT url, playCount, lastPlayed, skipCount, lastSkipped, dynPSval, remote, urlmd5, musicbrainz_id
				FROM alternativeplaycount");
			$dbh->do("DROP TABLE alternativeplaycount");
			$dbh->do("ALTER TABLE persistentdb.alternativeplaycount_v3new RENAME TO alternativeplaycount");
			$dbh->do("CREATE UNIQUE INDEX IF NOT EXISTS persistentdb.cpurlmd5UniqueIndex ON alternativeplaycount (urlmd5)");
			$dbh->do("CREATE INDEX IF NOT EXISTS persistentdb.cpmbidIndex ON alternativeplaycount (musicbrainz_id)");
			$dbh->do("CREATE INDEX IF NOT EXISTS persistentdb.cpurlIndex ON alternativeplaycount (url)");
			$dbh->commit;
		};
		if ($@) {
			$log->error("APC schema migration: failed to rebuild alternativeplaycount with case-insensitive musicbrainz_id, rolling back: $@");
			eval { $dbh->rollback; };
		}
	}

	main::DEBUGLOG && $log->is_debug && $log->debug("APC schema migration v$migrationVersion complete.");
}

sub populateAPCtable {
	my $isRestore = shift;
	my $dbh = Slim::Schema->dbh;

	if (!$isRestore && $prefs->get('dbpoplmsvalues')) {
		# populate table with playCount + lastPlayed values from tracks_persistent
		main::DEBUGLOG && $log->is_debug && $log->debug('Populating empty APC table with values from LMS persistent database.');
		my $minPlayCount = ($prefs->get('dbpoplmsminplaycount') || 1) + 0;
		my $sth = $dbh->prepare("with pop_source as (
			select
				tracks.url as srcUrl,
				tracks.urlmd5 as srcUrlmd5,
				tracks.remote as srcRemote,
				tracks.musicbrainz_id as srcMbid,
				coalesce(
					(select tp.playCount from tracks_persistent tp where tp.urlmd5 = tracks.urlmd5 limit 1),
					(select tp.playCount from tracks_persistent tp where tp.url = tracks.url limit 1)
				) as srcPlayCount,
				coalesce(
					(select tp.lastPlayed from tracks_persistent tp where tp.urlmd5 = tracks.urlmd5 limit 1),
					(select tp.lastPlayed from tracks_persistent tp where tp.url = tracks.url limit 1)
				) as srcLastPlayed
			from tracks
			where tracks.audio = 1
			and tracks.content_type != 'cpl'
			and tracks.content_type != 'src'
			and tracks.content_type != 'ssp'
			and tracks.content_type != 'dir'
			and tracks.content_type is not null
			and (tracks.remote = 0 or tracks.extid is not null)
			and not exists (select 1 from alternativeplaycount where alternativeplaycount.urlmd5 = tracks.urlmd5)
			and not exists (select 1 from alternativeplaycount where alternativeplaycount.url = tracks.url)
		)
		insert into alternativeplaycount (url, playCount, lastPlayed, urlmd5, remote, musicbrainz_id)
		select
			srcUrl,
			case when ifnull(srcPlayCount, 0) >= ? then srcPlayCount else null end,
			case when ifnull(srcPlayCount, 0) >= ? then srcLastPlayed else null end,
			srcUrlmd5, srcRemote, srcMbid
		from pop_source");
		my $count = 0;
		eval {
			$count = $sth->execute($minPlayCount, $minPlayCount);
			if ($count eq '0E0') {
				$count = 0;
			}
		};
		if ($@) {
			$log->error("Database error: $@\n");
		}
		$sth->finish();
	} else {
		# insert only values for track url, urlmd5 & musicbrainz_id
		main::DEBUGLOG && $log->is_debug && $log->debug('Copying values for url, urlmd5 and musicbrainz id to empty APC table.');
		my $sth = $dbh->prepare("insert into alternativeplaycount (url, urlmd5, remote, musicbrainz_id)
			select tracks.url, tracks.urlmd5, tracks.remote, tracks.musicbrainz_id
			from tracks
			where tracks.audio = 1
			and tracks.content_type != 'cpl'
			and tracks.content_type != 'src'
			and tracks.content_type != 'ssp'
			and tracks.content_type != 'dir'
			and tracks.content_type is not null
			and (tracks.remote = 0 or tracks.extid is not null)
			and not exists (select 1 from alternativeplaycount where alternativeplaycount.urlmd5 = tracks.urlmd5)
			and not exists (select 1 from alternativeplaycount where alternativeplaycount.url = tracks.url)");
		eval {
			$sth->execute();
		};
		if ($@) {
			$log->error("Database error: $@\n");
		}
		$sth->finish();
	}
	if (!$isRestore && $prefs->get('dbpopdpsv')) {
		populateDPSV();
	} else {
		$prefs->set('status_resetapcdatabase', 0);
	}
	main::DEBUGLOG && $log->is_debug && $log->debug('Finished populating APC database table');
}

sub populateDPSV {
	my $popMethod = $prefs->get('dbpopdpsvinitial');
	my $dbh = Slim::Schema->dbh;
	# revisit both methods when LMS uses SQLite version >= 3.33.0 that supports update FROM
	if ($popMethod == 2) {
		eval { $dbh->do("update alternativeplaycount set dynPSval = case when (ifnull(playCount, 0) > 0 and ifnull(skipCount, 0) == 0) then playCount when (ifnull(playCount, 0) == 0 and skipCount == 1) then cast(95 as float)/100 when (ifnull(playCount, 0) == 0 and ifnull(skipCount, 0) > 1) then cast(1 as float)/skipCount when (ifnull(playCount, 0) > 0 and ifnull(skipCount, 0) > 0) then cast(playCount as float)/skipCount end where ifnull(alternativeplaycount.playCount, 0) > 0 or ifnull(alternativeplaycount.skipCount, 0) > 0;") };
		if ($@) { $log->error("Database error: $@"); }
		eval { $dbh->do("update alternativeplaycount set dynPSval = case when (dynPSval == 1 and ifnull(skipCount, 0) == 0) then 10 when dynPSval == 1 then 0 when (dynPSval > 1 and dynPSval <= 15) then 10 when (dynPSval > 15 and dynPSval <= 25) then 20 when (dynPSval > 25 and dynPSval <= 35) then 30 when (dynPSval > 35 and dynPSval <= 45) then 40 when (dynPSval > 45 and dynPSval <= 55) then 50 when (dynPSval > 55 and dynPSval <= 65) then 60 when (dynPSval > 65 and dynPSval <= 75) then 70 when (dynPSval > 75 and dynPSval <= 85) then 80 when (dynPSval > 85 and dynPSval <= 95) then 90 when dynPSval > 95 then 100 when (dynPSval < 1 and dynPSval > cast(85 as float)/100) then -10 when (dynPSval <= cast(85 as float)/100 and dynPSval > cast(75 as float)/100) then -20 when (dynPSval <= cast(75 as float)/100 and dynPSval > cast(65 as float)/100) then -30 when (dynPSval <= cast(65 as float)/100 and dynPSval > cast(55 as float)/100) then -40 when (dynPSval <= cast(55 as float)/100 and dynPSval > cast(45 as float)/100) then -50 when (dynPSval <= cast(45 as float)/100 and dynPSval > cast(35 as float)/100) then -60 when (dynPSval <= cast(35 as float)/100 and dynPSval > cast(25 as float)/100) then -70 when (dynPSval <= cast(25 as float)/100 and dynPSval > cast(15 as float)/100) then -80 when (dynPSval <= cast(15 as float)/100 and dynPSval > cast(5 as float)/100) then -90 when dynPSval <= cast(5 as float)/100 then -100 end;") };
		if ($@) { $log->error("Database error: $@"); }
		main::DEBUGLOG && $log->is_debug && $log->debug('Finished populating DPSV column with values calculated using APC play count/skip count ratio');

	} elsif ($popMethod == 3) {
		# get all rated tracks
		my %ratedTracks = ();
		my ($trackURLmd5, $trackRating);
		my $sth = $dbh->prepare("select tracks_persistent.urlmd5, tracks_persistent.rating from tracks_persistent where tracks_persistent.rating > 0");
		eval {
			$sth->execute();
			$sth->bind_col(1, \$trackURLmd5);
			$sth->bind_col(2, \$trackRating);
			while ($sth->fetch()) {
				my $dpsv = 0;
				# use rating to determine DPSV
				$dpsv = -100 if $trackRating > 0 and $trackRating <= 5;
				$dpsv = -80 if $trackRating > 5 and $trackRating <= 15;
				$dpsv = -60 if $trackRating > 15 and $trackRating <= 25;
				$dpsv = -40 if $trackRating > 25 and $trackRating <= 35;
				$dpsv = -20 if $trackRating > 35 and $trackRating <= 45;
				$dpsv = 0 if $trackRating > 45 and $trackRating <= 55;
				$dpsv = 20 if $trackRating > 55 and $trackRating <= 65;
				$dpsv = 40 if $trackRating > 65 and $trackRating <= 75;
				$dpsv = 60 if $trackRating > 75 and $trackRating <= 85;
				$dpsv = 80 if $trackRating > 85 and $trackRating <= 95;
				$dpsv = 100 if $trackRating > 95;
				$ratedTracks{$trackURLmd5} = $dpsv;
			}
		};
		if ($@) { $log->error("Database error: $@"); }
		$sth->finish;

		# set dynPSval db values
		my $sthUpdate = $dbh->prepare_cached("update alternativeplaycount set dynPSval = ? where alternativeplaycount.urlmd5 = ?");
		foreach my $trackurlmd5 (keys %ratedTracks) {
			eval { $sthUpdate->execute($ratedTracks{$trackurlmd5}, $trackurlmd5) };
			$log->error("Database error: $@") if $@;
		}
		$sthUpdate->finish();
		main::DEBUGLOG && $log->is_debug && $log->debug('Finished populating DPSV column with values derived from track ratings');
	} else {
		main::DEBUGLOG && $log->is_debug && $log->debug('DPSV already null');
	}
	$prefs->set('status_resetapcdatabase', 0);
}

sub resetColValues {
	my $type = shift;
	return if !$type;

	my $dbh = Slim::Schema->dbh;
	my $sqlstatement = "update alternativeplaycount ";
	if ($type eq 'playcount') {
		$sqlstatement .= "set playCount = null, lastPlayed = null where ifnull(playCount, 0) != 0";
	} elsif ($type eq 'skipcount') {
		$sqlstatement .= "set skipCount = null, lastSkipped = null where ifnull(skipCount, 0) != 0";
	} elsif ($type eq 'dpsv') {
		$sqlstatement .= "set dynPSval = null where ifnull(dynPSval, 0) != 0";
	}
	eval { $dbh->do($sqlstatement) };
	if ($@) { $log->error("Database error: $@"); }
	main::DEBUGLOG && $log->is_debug && $log->debug("Finished resetting $type column");
	populateDPSV() if $type eq 'dpsv';
}

sub refreshDatabase {
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug("Can't refresh database until library scan is completed.");
		return;
	}

	_relinkRenamedTracks();

	removeDeadTracks();

	my $dbh = Slim::Schema->dbh;

	# add new tracks
	main::DEBUGLOG && $log->is_debug && $log->debug('Add new tracks to the APC table.');
	eval { $dbh->do("insert into alternativeplaycount (url, urlmd5, remote, musicbrainz_id)
		select tracks.url, tracks.urlmd5, tracks.remote, tracks.musicbrainz_id
		from tracks
		where tracks.audio = 1
		and tracks.content_type != 'cpl'
		and tracks.content_type != 'src'
		and tracks.content_type != 'ssp'
		and tracks.content_type != 'dir'
		and tracks.content_type is not null
		and (tracks.remote = 0 or tracks.extid is not null)
		and not exists (select 1 from alternativeplaycount where alternativeplaycount.urlmd5 = tracks.urlmd5)
		and not exists (select 1 from alternativeplaycount where alternativeplaycount.url = tracks.url)") };
	if ($@) {
		$log->error("Database error: $@\n");
	}

	# refresh MusicBrainz IDs in APC table (unary plus on tracks.audio to prevent full table scan per APC row if table statistics are missing)
	main::DEBUGLOG && $log->is_debug && $log->debug('Refreshing MusicBrainz IDs.');
	eval { $dbh->do("update alternativeplaycount set musicbrainz_id = (
		select tracks.musicbrainz_id from tracks where (tracks.urlmd5 = alternativeplaycount.urlmd5 or tracks.url = alternativeplaycount.url) and +tracks.audio = 1 and tracks.content_type != 'ssp'
	)
	where (
		select count(*) from tracks where (tracks.urlmd5 = alternativeplaycount.urlmd5 or tracks.url = alternativeplaycount.url) and +tracks.audio = 1 and tracks.content_type != 'ssp'
	) = 1;") };
	if ($@) {
		$log->error("Database error: $@\n");
	}

	eval { $dbh->do("analyze alternativeplaycount;") };
	if ($@) { $log->error("Database error: $@"); }

	main::DEBUGLOG && $log->is_debug && $log->debug('DB refresh complete.');
	setTimers();
}

sub setTimers {
	Slim::Utils::Timers::setTimer(undef, time() + 2, \&autoIncDpsvScheduler) if $prefs->get('autoincdpsv_interval');
	Slim::Utils::Timers::setTimer(undef, time() + 10, \&backupScheduler);
}

sub _relinkRenamedTracks {
	my $dbh = Slim::Schema->dbh;
	main::DEBUGLOG && $log->is_debug && $log->debug('Trying to relink APC rows for renamed/moved tracks via musicbrainz_id before dead tracks are removed.');

	eval {
		my $candidateSth = $dbh->prepare("select rowid, musicbrainz_id from alternativeplaycount
			where musicbrainz_id is not null and musicbrainz_id != ''
			and urlmd5 not in (select urlmd5 from tracks)
			and url not in (select url from tracks)");
		$candidateSth->execute();
		my $rows = $candidateSth->fetchall_arrayref({});
		$candidateSth->finish();

		if (@$rows) {
			# tracks.musicbrainz_id has no index: look up all candidate MBIDs in a few chunked scans instead of one scan per candidate
			my %targets;
			my @candidateMBIDs = keys %{{map { lc($_->{'musicbrainz_id'}) => 1 } @$rows}};
			while (my @chunk = splice(@candidateMBIDs, 0, 500)) {
				my $targetSth = $dbh->prepare('select musicbrainz_id, url, urlmd5 from tracks where musicbrainz_id collate nocase in ('.join(',', ('?') x @chunk).')');
				$targetSth->execute(@chunk);
				while (my ($targetMBID, $targetUrl, $targetUrlmd5) = $targetSth->fetchrow_array()) {
					push @{$targets{lc($targetMBID)}}, {url => $targetUrl, urlmd5 => $targetUrlmd5};
				}
				$targetSth->finish();
			}

			my $sourceCountSth = $dbh->prepare_cached("select count(*) from alternativeplaycount where musicbrainz_id = ?");
			my $targetTakenSth = $dbh->prepare_cached("select count(*) from alternativeplaycount where urlmd5 = ?");
			my $updateSth = $dbh->prepare_cached("update alternativeplaycount set url = ?, urlmd5 = ? where rowid = ?");

			foreach my $row (@$rows) {
				my $targets = $targets{lc($row->{'musicbrainz_id'})} || [];
				next if scalar(@$targets) != 1;

				$sourceCountSth->execute($row->{'musicbrainz_id'});
				my ($sourceCount) = $sourceCountSth->fetchrow_array();
				next if $sourceCount != 1;

				$targetTakenSth->execute($targets->[0]->{'urlmd5'});
				my ($targetTaken) = $targetTakenSth->fetchrow_array();
				next if $targetTaken;

				main::DEBUGLOG && $log->is_debug && $log->debug("Relinking rowid $row->{'rowid'} (mbid $row->{'musicbrainz_id'}) to $targets->[0]->{'url'}");
				$updateSth->execute($targets->[0]->{'url'}, $targets->[0]->{'urlmd5'}, $row->{'rowid'});
			}

			$sourceCountSth->finish();
			$targetTakenSth->finish();
			$updateSth->finish();
		}
	};
	if ($@) {
		$log->error("Database error while relinking renamed tracks via musicbrainz_id: $@\n");
	}

	main::DEBUGLOG && $log->is_debug && $log->debug('Finished relinking renamed tracks.');
}

sub removeDeadTracks {
	my $dbh = Slim::Schema->dbh;
	main::DEBUGLOG && $log->is_debug && $log->debug('Removing dead tracks from APC database table that no longer exist in LMS database');
	eval {$dbh->do("delete from alternativeplaycount where alternativeplaycount.urlmd5 not in (select urlmd5 from tracks) and alternativeplaycount.url not in (select url from tracks)")};
	if ($@) {
		$log->error("Database error: $@\n");
	}

	main::DEBUGLOG && $log->is_debug && $log->debug('Finished removing dead tracks from APC database table.');
}


## misc

sub resetLMSvalues {
	my $dbh = Slim::Schema->dbh;
	main::DEBUGLOG && $log->is_debug && $log->debug('Resetting play count and date last played values of the LMS tracks_persistent table to APC values');

	eval { $dbh->do("update tracks_persistent set
		playCount = (select alternativeplaycount.playCount from alternativeplaycount where alternativeplaycount.urlmd5 = tracks_persistent.urlmd5 or alternativeplaycount.url = tracks_persistent.url),
		lastPlayed = (select round(alternativeplaycount.lastPlayed,0) from alternativeplaycount where alternativeplaycount.urlmd5 = tracks_persistent.urlmd5 or alternativeplaycount.url = tracks_persistent.url)
		where (select count(*) from alternativeplaycount where alternativeplaycount.urlmd5 = tracks_persistent.urlmd5 or alternativeplaycount.url = tracks_persistent.url) = 1") };
	if ($@) {
		$log->error("Database error: $@\n");
	}

	main::DEBUGLOG && $log->is_debug && $log->debug('Finished resetting LMS to APC values.');
}

sub resetAPCDatabase {
	my $isRestore = shift; # don't copy data from tracks_persistent when restoring
	if ($prefs->get('status_resetapcdatabase')) {
		$log->warn('A database reset is already in progress, please wait for the previous reset to finish');
		return;
	}
	$prefs->set('status_resetapcdatabase', 1);

	my $dbh = Slim::Schema->dbh;
	eval { $dbh->do("delete from alternativeplaycount") };
	if ($@) { $log->error("Database error: $@"); }
	main::DEBUGLOG && $log->is_debug && $log->debug('APC table cleared');

	populateAPCtable($isRestore);
}

sub _setRefreshCBTimer {
	main::DEBUGLOG && $log->is_debug && $log->debug('Killing existing timers for post-scan refresh to prevent multiple calls');
	Slim::Utils::Timers::killOneTimer(undef, \&delayedPostScanRefresh);
	main::DEBUGLOG && $log->is_debug && $log->debug('Scheduling a delayed post-scan refresh');
	Slim::Utils::Timers::setTimer(undef, time() + $prefs->get('postscanscheduledelay'), \&delayedPostScanRefresh);
}

sub delayedPostScanRefresh {
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Scan in progress. Waiting for current scan to finish.');
		_setRefreshCBTimer();
	} else {
		main::DEBUGLOG && $log->is_debug && $log->debug('Starting post-scan database table refresh.');
		initDatabase();
	}
}

sub createAPCfolder {
	my $apcParentFolderPath = $prefs->get('apcparentfolderpath') || Slim::Utils::OSDetect::dirsFor('prefs');
	my $apcFolderPath = catdir($apcParentFolderPath, 'AlternativePlayCount');
	eval {
		mkdir($apcFolderPath, 0755) unless (-d $apcFolderPath);
	} or do {
		$log->error("Could not create AlternativePlayCount folder in parent folder '$apcParentFolderPath'! Please make sure that LMS has read/write permissions (755) for the parent folder.");
		return;
	};
	$prefs->set('apcfolderpath', $apcFolderPath);
}

sub normaliseTrackTitle {
	my $title = shift;
	return if !$title;
	$title =~ s/[\[\(].*[\)\]]*//g; # delete everything between brackets + parentheses
	$title =~ s/((bonus|deluxe|12“|live|extended|instrumental|edit|interlude|alt\.|alternate|alternative|album|single|ep|maxi)+[ -]*(version|remix|mix|take|track))//ig; # delete some common words
	$title = uc(Slim::Utils::Text::ignoreCase($title, 1));
	return $title;
}

sub _getCurrentRatingValue {
	my $track = shift;
	if ($ratingslight_enabled) {
		my $ratingpercentage = eval { Slim::Control::Request::executeRequest(undef, ['ratingslight', 'getrating', 'track_id:'.$track->id])->getResult('ratingpercentage') };
		if ($@) {
			$log->error("Error querying RatingsLight for current rating, falling back to LMS accessor: $@");
		} elsif (defined $ratingpercentage) {
			return $ratingpercentage;
		}
	}
	return $track->rating || 0;
}

sub getAppendedRatingText {
	my $rating100ScaleValue = shift;
	my $nobreakspace = HTML::Entities::decode_entities('&#xa0;');
	my $displayratingchar = $prefs->get('displayratingchar');
	my $ratingchar = $displayratingchar ? HTML::Entities::decode_entities('&#x2605;') : ' *';
	my $fractionchar = HTML::Entities::decode_entities('&#xbd;');
	my $text = '';

	if ($rating100ScaleValue > 0) {
		my $detecthalfstars = ($rating100ScaleValue/2) % 2;
		my $ratingstars = $rating100ScaleValue / 20;
		if ($detecthalfstars == 1) {
			$ratingstars = floor($ratingstars);
			$text = $displayratingchar ? ($ratingchar x $ratingstars) . $fractionchar : ($ratingchar x $ratingstars) . ' ' . $fractionchar;
		} else {
			$text = ($ratingchar x $ratingstars);
		}
		$text = $displayratingchar ? $nobreakspace . HTML::Entities::decode_entities('&#x2022;') . $nobreakspace . $text : $nobreakspace . '(' . $text . $nobreakspace . ')';
	}
	return $text;
}

sub _isNonTrackRow {
	my $track = shift;
	my $contentType = blessed($track) ? $track->content_type : undef;
	return 0 unless $contentType && $nonTrackContentTypes{$contentType};
	main::DEBUGLOG && $log->is_debug && $log->debug('Ignoring non-track row. Content type: '.$contentType.' ## URL: '.($track->url // 'n/a'));
	return 1;
}

sub _clearPluginData {
	my ($client, @keys) = @_;

	# pluginData() ignores undef values, so the keys have to be deleted
	my $pluginData = $client->pluginData();
	return unless $pluginData;
	delete $pluginData->{$_} foreach @keys;
}

sub getTrackMBID {
	my $track = shift;
	my $trackMBID = $track->musicbrainz_id;
	$trackMBID = undef if (defined $trackMBID && $trackMBID !~ /.*-.*/);
	return $trackMBID;
}

sub _updateAPCbyUrlmd5OrUrl {
	my ($setClause, $trackURLmd5, $trackURL, @setBindParams) = @_;
	my $dbh = Slim::Schema->dbh;
	my $rowsAffected = eval { $dbh->do("update alternativeplaycount $setClause where urlmd5 = ?", undef, @setBindParams, $trackURLmd5) };
	if ($@) { $log->error("Database error: $@"); }
	if (!$rowsAffected || $rowsAffected == 0) {
		$rowsAffected = eval { $dbh->do("update alternativeplaycount $setClause where url = ?", undef, @setBindParams, $trackURL) };
		if ($@) { $log->error("Database error: $@"); }
	}
	return $rowsAffected;
}

sub _getRequestParamVal {
	my ($request, $paramName, $optional) = @_;
	my $paramVal = $request->getParam('_'.$paramName);
	if (defined($paramVal) && $paramVal =~ /^$paramName:(.*)$/) {
		$paramVal = $1;
		return $paramVal;
	} elsif (defined($paramVal)) {
		return $paramVal;
	} else {
		$log->error("Missing parameter: $paramName. Provided $paramName = ".Data::Dump::dump($paramVal)) unless $optional;
		return;
	}
}

sub trimStringLength {
	my ($thisString, $maxlength) = @_;
	if (defined $thisString && length($thisString) > $maxlength) {
		$thisString = substr($thisString, 0, $maxlength) . '...';
	}
	return $thisString;
}

sub round {
	my ($value, $decimals) = @_;
	return 0 unless defined $value && $value != 0;
	$decimals = 2 unless defined $decimals;
	my $factor = 10**$decimals;
	return int($value * $factor + 0.5) / $factor if $value >= 0;
	return int($value * $factor - 0.5) / $factor if $value < 0;
}

sub formatRatingForDisplay {
	my ($rating100, $showRaw) = @_;
	return 0 unless defined $rating100 && $rating100 > 0;
	# round to nearest half star
	my $rounded100 = int(($rating100 + 5) / 10) * 10;
	$rounded100 = 100 if $rounded100 > 100;
	my $starsVal = $rounded100 / 20;
	return $showRaw ? "$starsVal ($rating100)" : "$starsVal";
}

sub padnum {
	use integer;
	sprintf("%02d", $_[0]);
}

sub weight {
	return 85;
}

*escape = \&URI::Escape::uri_escape_utf8;
*unescape = \&URI::Escape::uri_unescape;

1;
