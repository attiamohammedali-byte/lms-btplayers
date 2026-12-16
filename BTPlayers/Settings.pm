package Plugins::BTPlayers::Settings;

use strict;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;
use Slim::Utils::Log;

my $prefs = preferences('plugin.btplayers');
my $log   = logger('plugin.btplayers');

my $MAC = qr/^([0-9A-F]{2}:){5}[0-9A-F]{2}$/i;

sub name {
	return Slim::Web::HTTP::CSRF->protectName('PLUGIN_BTPLAYERS');
}

sub page {
	return Slim::Web::HTTP::CSRF->protectURI('plugins/BTPlayers/settings/basic.html');
}

sub prefs {
	return ($prefs, qw(backend outputTemplate alsaParams rates autoRate idleClose alwaysOn autoConnect
		reconnectInterval powerOffDisconnect pollInterval server extraOpts binary debugLevel));
}

sub handler {
	my ($class, $client, $params, $callback, @args) = @_;

	my $plugin = 'Plugins::BTPlayers::Plugin';

	# buttons: btaction_<verb> or btaction_<verb>_<MAC>
	for my $key (grep { /^btaction_/ } keys %$params) {
		my ($verb, $mac) = $key =~ /^btaction_(scan|pair|connect|disconnect|remove|power|refresh)(?:_(.+))?$/ or next;

		if ($verb eq 'scan')      { $plugin->queueAction('scan', 20) }
		elsif ($verb eq 'power')  { $plugin->queueAction('power', 'on') }
		elsif ($verb eq 'refresh'){ }
		elsif ($mac && $mac =~ $MAC) {
			$mac = uc $mac;
			if ($verb eq 'pair') {
				# a freshly paired device becomes a player right away
				my $devices = $prefs->get('devices') || {};
				$devices->{$mac} ||= { enabled => 1 };
				$prefs->set('devices', $devices);
			}
			elsif ($verb eq 'remove') {
				my $devices = $prefs->get('devices') || {};
				delete $devices->{$mac};
				$prefs->set('devices', $devices);
			}
			$plugin->queueAction($verb, $mac);
		}
	}

	# per-device settings
	if ($params->{saveSettings}) {
		my $devices = $prefs->get('devices') || {};
		my @macs = ref $params->{dev_list} ? @{$params->{dev_list}} : ($params->{dev_list} || ());

		for my $mac (grep { $_ =~ $MAC } map { uc } @macs) {
			my $dev = $devices->{$mac} || {};
			$dev->{enabled} = $params->{"dev_enabled_$mac"} ? 1 : 0;
			($dev->{name}   = $params->{"dev_name_$mac"}   // '') =~ s/^\s+|\s+$//g;
			($dev->{output} = $params->{"dev_output_$mac"} // '') =~ s/^\s+|\s+$//g;
			$devices->{$mac} = $dev;
		}
		$prefs->set('devices', $devices);
	}

	$plugin->refreshNow;

	$params->{bt} = $plugin->state;

	return $class->SUPER::handler($client, $params, $callback, @args);
}

1;
