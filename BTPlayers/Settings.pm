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
	return ($prefs, qw(localEnabled backend outputTemplate alsaParams rates autoRate idleClose alwaysOn autoConnect
		reconnectInterval powerOffDisconnect pollInterval server remoteServer extraOpts binary debugLevel));
}

sub handler {
	my ($class, $client, $params, $callback, @args) = @_;

	my $plugin = 'Plugins::BTPlayers::Plugin';

	if ($params->{saveSettings}) {
		# remote hosts: remote_url_N / remote_token_N / remote_name_N / remote_delete_N
		my @remotes;
		for my $i (0 .. 20) {
			my $url = $params->{"remote_url_$i"};
			next unless defined $url && $url =~ /\S/;
			next if $params->{"remote_delete_$i"};
			my $id = $plugin->hostIdFromUrl($url);
			if (!$id) {
				$params->{warning} .= "Invalid agent address: $url<br>";
				next;
			}
			(my $token = $params->{"remote_token_$i"} // '') =~ s/\s+//g;
			(my $name  = $params->{"remote_name_$i"}  // '') =~ s/^\s+|\s+$//g;
			push @remotes, { url => $id, token => $token, name => $name };
		}
		$prefs->set('remotes', \@remotes);

		# per-device settings
		my $devices = $prefs->get('devices') || {};
		my @keys = ref $params->{dev_list} ? @{$params->{dev_list}} : ($params->{dev_list} || ());

		for my $key (@keys) {
			my ($host, $mac) = Plugins::BTPlayers::Plugin::splitKey($key);
			next unless $mac =~ $MAC;
			$key = Plugins::BTPlayers::Plugin::devKey($host, $mac);
			my $dev = $devices->{$key} || {};
			$dev->{enabled} = $params->{"dev_enabled_$key"} ? 1 : 0;
			($dev->{name}   = $params->{"dev_name_$key"}   // '') =~ s/^\s+|\s+$//g;
			($dev->{output} = $params->{"dev_output_$key"} // '') =~ s/^\s+|\s+$//g;
			$devices->{$key} = $dev;
		}
		$prefs->set('devices', $devices);
	}

	# buttons: btaction|<verb>|<host>[|<MAC>]
	for my $param (grep { /^btaction\|/ } keys %$params) {
		my (undef, $verb, $host, $mac) = split /\|/, $param;
		next unless $verb && $host;

		if    ($verb eq 'scan')    { $plugin->queueAction($host, 'scan', 20) }
		elsif ($verb eq 'power')   { $plugin->queueAction($host, 'power', 'on') }
		elsif ($verb eq 'refresh') { }
		elsif ($verb =~ /^(pair|connect|disconnect|remove)$/ && $mac && $mac =~ $MAC) {
			$mac = uc $mac;
			my $key = Plugins::BTPlayers::Plugin::devKey($host, $mac);
			my $devices = $prefs->get('devices') || {};
			if ($verb eq 'pair') {
				# a freshly paired device becomes a player right away
				$devices->{$key} ||= { enabled => 1 };
				$prefs->set('devices', $devices);
			}
			elsif ($verb eq 'remove') {
				delete $devices->{$key};
				$prefs->set('devices', $devices);
			}
			$plugin->queueAction($host, $verb, $mac);
		}
	}

	$plugin->refreshNow;

	$params->{bt} = $plugin->state;

	return $class->SUPER::handler($client, $params, $callback, @args);
}

1;
