package Plugins::BTPlayers::Plugin;

# Bluetooth Players for Lyrion Music Server
# Pairs Bluetooth speakers/headphones through BlueZ and runs one squeezelite
# instance per device, so each one shows up as a Squeezebox player.
# Devices can be attached to this server ("local") or to remote hosts running
# btplayers-agent (e.g. a small ARM board next to the speakers).
#
# This program is free software; you can redistribute it and/or modify
# it under the terms of the GNU General Public License, version 3.

use strict;
use base qw(Slim::Plugin::Base);

use File::Spec::Functions qw(catdir catfile);
use JSON::XS::VersionOneAndTwo;
use Proc::Background;

use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Network;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Utils::OSDetect;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.btplayers',
	defaultLevel => 'INFO',
	description  => 'PLUGIN_BTPLAYERS',
});

my $prefs = preferences('plugin.btplayers');

$prefs->init({
	devices           => {},        # key => { enabled, name, output }; key = MAC (local) or "host/MAC" (remote)
	remotes           => [],        # [ { url, token, name } ]
	localEnabled      => 1,         # use this server's own Bluetooth
	backend           => 'bluealsa', # bluealsa | pulse | custom
	outputTemplate    => 'bluealsa:DEV=%MAC%,PROFILE=a2dp',
	alsaParams        => '200:4::0',
	rates             => '44100,48000',
	autoRate          => 1,         # pin squeezelite to the BlueALSA link rate once known
	idleClose         => 10,
	alwaysOn          => 1,
	autoConnect       => 1,
	reconnectInterval => 0,
	powerOffDisconnect=> 0,
	pollInterval      => 10,
	server            => '127.0.0.1',
	remoteServer      => '',        # LMS address given to remote players; empty = as seen by the agent
	extraOpts         => '',
	binary            => '',
	debugLevel        => '',
});

$prefs->setValidate({ validator => 'intlimit', low => 0, high => 3600 }, qw(idleClose reconnectInterval));
$prefs->setValidate({ validator => 'intlimit', low => 3, high => 600 }, 'pollInterval');

use constant TICK => 2;
use constant AGENT_PORT => 9876;

my $basedir;
my $helper;
my $binary;          # squeezelite selected for this machine
my $binaryInfo = ''; # human readable
my $cacheDir;

my %hosts;           # id => host state, see _newHost
my %lastConnect;     # device key => time

sub initPlugin {
	my $class = shift;

	if (Slim::Utils::OSDetect::OS() ne 'unix') {
		$log->error('Bluetooth Players only works on Linux (BlueZ).');
		return;
	}

	$basedir = $class->_pluginDataFor('basedir');
	$helper  = catfile($basedir, 'Bin', 'bt-helper.sh');
	chmod 0755, $helper;

	_selectBinary();

	$cacheDir = preferences('server')->get('cachedir');

	if (main::WEBUI) {
		require Plugins::BTPlayers::Settings;
		Plugins::BTPlayers::Settings->new;
	}

	$prefs->setChange(sub { _selectBinary() }, 'binary');

	Slim::Control::Request::subscribe(\&_onPlayerEvent, [['play', 'playlist', 'pause', 'power']]);

	$class->SUPER::initPlugin(@_);

	Slim::Utils::Timers::setTimer(undef, time() + 1, \&_tick);
}

sub shutdownPlugin {
	Slim::Control::Request::unsubscribe(\&_onPlayerEvent);
	Slim::Utils::Timers::killTimers(undef, \&_tick);
	# local players stop with LMS; remote agents keep theirs running on purpose
	if (my $h = $hosts{local}) {
		_stopLocalPlayer($h, $_) for keys %{$h->{procs}};
		for (qw(statusProc actionProc)) { $h->{$_}->die if $h->{$_} && $h->{$_}->alive }
	}
}

# ---------------------------------------------------------------- hosts

sub hostIdFromUrl {
	my ($class, $url) = @_;
	$url = lc($url || '');
	$url =~ s{^\s*https?://}{};
	$url =~ s{[/\s].*$}{};
	return '' unless $url =~ /^[a-z0-9.\-\[\]:]+$/;
	$url .= ':' . AGENT_PORT unless $url =~ /:\d+$/;
	return $url;
}

sub _newHost {
	my ($id, $remote) = @_;
	return {
		id       => $id,
		remote   => $remote ? 1 : 0,
		url      => $remote ? "http://$id" : '',
		token    => $remote ? $remote->{token} : '',
		name     => $remote ? ($remote->{name} || $id) : 'This server',
		bt       => {},      # MAC => { name, paired, trusted, connected, icon, audio, rate }
		diag     => {},
		ctrl     => '',
		statusOk => 0,
		lastPoll => 0,
		queue    => [],
		action   => undef,
		lastActionDesc => '',
		lastActionLog  => '',
		procs    => {},      # local: MAC => { proc, cmd, started, failures, nextTry }
		players  => {},      # remote: MAC => { running, uptime, restarts } as reported by the agent
		pushed   => '',      # remote: last desired-state JSON sent
		lastPush => 0,
		error    => '',
		info     => {},
	};
}

# create/forget host entries to match prefs
sub _syncHosts {
	my %want;
	$want{local} = undef if $prefs->get('localEnabled');
	for my $r (@{ $prefs->get('remotes') || [] }) {
		my $id = __PACKAGE__->hostIdFromUrl($r->{url}) or next;
		$want{$id} = $r;
	}

	for my $id (keys %hosts) {
		next if exists $want{$id};
		if ($id eq 'local') {
			my $h = $hosts{local};
			_stopLocalPlayer($h, $_) for keys %{$h->{procs}};
		}
		delete $hosts{$id};
	}

	for my $id (keys %want) {
		if (!$hosts{$id}) {
			$hosts{$id} = _newHost($id, $want{$id});
			_remoteInfo($hosts{$id}) if $hosts{$id}->{remote};
		}
		elsif ($want{$id}) {
			$hosts{$id}->{token} = $want{$id}->{token};
			$hosts{$id}->{name}  = $want{$id}->{name} || $id;
		}
	}
}

# device key <-> (host, MAC)
sub devKey { my ($hostId, $mac) = @_; return $hostId eq 'local' ? uc($mac) : "$hostId/" . uc($mac) }

sub splitKey {
	my $key = shift;
	return ('local', uc $key) unless $key =~ m{/};
	my ($host, $mac) = $key =~ m{^(.+)/([0-9A-Fa-f:]{17})$};
	return ($host, uc($mac || ''));
}

sub _hostDevices {
	my $h = shift;
	my $devices = $prefs->get('devices') || {};
	my %out;
	for my $key (keys %$devices) {
		my ($host, $mac) = splitKey($key);
		$out{$mac} = $devices->{$key} if $host eq $h->{id};
	}
	return \%out;
}

# ---------------------------------------------------------------- binaries (local host)

sub _candidates {
	my $arch = Slim::Utils::OSDetect::details()->{osArch} || '';
	my @order;

	# Perl's arch tells us the userland, which matters on 64-bit kernels running 32-bit OSes.
	if    ($arch =~ /x86_64|amd64/i)        { @order = ('x86_64') }
	elsif ($arch =~ /aarch64|arm64/i)       { @order = ('aarch64', 'armhf') }
	elsif ($arch =~ /arm/i)                 { @order = ('armhf') }
	else                                    { @order = ('x86_64', 'aarch64', 'armhf') }

	return map { catfile($basedir, 'Bin', $_, 'squeezelite') } @order;
}

sub _selectBinary {
	$binary = undef;
	my @candidates = $prefs->get('binary') ? ($prefs->get('binary')) : _candidates();
	push @candidates, grep { $_ } map { Slim::Utils::Misc::findbin($_) } qw(squeezelite) unless $prefs->get('binary');

	for my $bin (@candidates) {
		next unless $bin && -e $bin;
		chmod 0755, $bin if index($bin, $basedir) == 0;
		my $out = `"$bin" -? 2>&1`;
		if ($out =~ /Squeezelite\s+([\w.-]+)/) {
			my $version = $1;
			my ($opts) = $out =~ /Build options:\s*(.*)/;
			$binary = $bin;
			$binaryInfo = "$bin (v$version" . ($opts ? ", $opts" : '') . ")";
			main::INFOLOG && $log->info("Using squeezelite $binaryInfo");
			last;
		}
		$log->warn("Can't run $bin: " . substr($out || $!, 0, 200));
	}

	$binaryInfo = 'no working squeezelite binary found' unless $binary;
	$log->error($binaryInfo) unless $binary;
}

# ---------------------------------------------------------------- main loop

sub _tick {
	Slim::Utils::Timers::killTimers(undef, \&_tick);

	eval {
		_syncHosts();
		for my $h (values %hosts) {
			eval { _hostTick($h) };
			$log->error("$h->{id}: $@") if $@;
		}
	};
	$log->error("tick: $@") if $@;

	Slim::Utils::Timers::setTimer(undef, time() + TICK, \&_tick);
}

sub _hostTick {
	my $h = shift;

	if (!$h->{remote}) {
		# local helper runs as a background process writing to a file
		if ($h->{statusProc} && !$h->{statusProc}->alive) {
			$h->{statusProc} = undef;
			_statusDone($h, _slurp(_localFile('status')));
		}
		if ($h->{actionProc} && !$h->{actionProc}->alive) {
			$h->{actionProc} = undef;
			_actionDone($h, _slurp(_localFile('action')));
		}
	}

	if (!$h->{action} && @{$h->{queue}}) {
		my $action = $h->{action} = shift @{$h->{queue}};
		$h->{lastActionDesc} = join(' ', @$action);
		$h->{lastActionLog} = '';
		main::INFOLOG && $log->info("Bluetooth [$h->{id}]: $h->{lastActionDesc}");
		_runHelper($h, 'action', @$action);
	}

	if (!$h->{statusBusy} && !$h->{action} && time() - $h->{lastPoll} >= $prefs->get('pollInterval')) {
		$h->{lastPoll} = time();
		$h->{statusBusy} = 1;
		_runHelper($h, 'status', 'status');
	}

	_supervise($h) if $h->{statusOk};
}

sub _localFile { catfile($cacheDir, "btplayers-$_[0].txt") }

# run bt-helper.sh with args, locally or through the agent; result goes to _statusDone/_actionDone
sub _runHelper {
	my ($h, $kind, @args) = @_;

	if (!$h->{remote}) {
		my $file = _localFile($kind);
		unlink $file;
		my $cmd = join(' ', 'exec', map { _q($_) } ($helper, @args)) . ' > ' . _q($file) . ' 2>&1';
		$h->{"${kind}Proc"} = Proc::Background->new('/bin/sh', '-c', $cmd);
		return;
	}

	my $timeout = { status => 25, scan => 100, pair => 100 }->{$args[0]} || 40;
	_agent($h, 'POST', '/helper', { args => \@args }, $timeout, sub {
		my ($res, $err) = @_;
		my $out = $res ? $res->{output} : "ERROR|agent: $err";
		$kind eq 'status' ? _statusDone($h, $out, $err) : _actionDone($h, $out);
	});
}

sub _statusDone {
	my ($h, $out, $err) = @_;
	$h->{statusBusy} = 0;
	if ($err) {
		$h->{error} = $err;
		return;
	}
	$h->{error} = '';
	_parseStatus($h, $out);
	$h->{statusOk} = 1;
	_supervise($h);
}

sub _actionDone {
	my ($h, $out) = @_;
	$h->{lastActionLog} = $out // '';
	main::INFOLOG && $log->info("$h->{lastActionDesc} [$h->{id}] finished:\n" . ($out // ''));
	_parseStatus($h, $out, 1);
	$h->{action} = undef;
	$h->{lastPoll} = 0;   # refresh status right away
}

sub _parseStatus {
	my ($h, $text, $partial) = @_;
	return unless defined $text;

	my $bt = $h->{bt};
	my %seen;
	for my $line (split /\n/, $text) {
		if ($line =~ /^DEV\|([0-9A-F:]{17})\|(\w*)\|(\w*)\|(\w*)\|([^|]*)\|(\w*)\|(.*)$/i) {
			my $mac = uc $1;
			my $connected = $4 eq 'yes';
			my $oldRate = $bt->{$mac} && $bt->{$mac}->{connected} ? $bt->{$mac}->{rate} : undef;
			$bt->{$mac} = {
				paired    => $2 eq 'yes',
				trusted   => $3 eq 'yes',
				connected => $connected,
				icon      => $5,
				audio     => $6 eq 'yes',
				name      => $7,
				rate      => $connected ? $oldRate : undef,
			};
			$seen{$mac} = 1;
		}
		elsif ($line =~ /^RATE\|([0-9A-F:]{17})\|(\d+)$/i) {
			my ($mac, $rate) = (uc $1, $2);
			$bt->{$mac}->{rate} = $rate if $bt->{$mac};
			_rememberRate($h, $mac, $rate);
		}
		elsif ($line =~ /^DIAG\|([^|]+)\|(.*)$/) {
			$h->{diag}->{$1} = $2;
		}
		elsif ($line =~ /^CTRL\|(.*)$/) {
			$h->{ctrl} = $1;
		}
	}

	# a full status poll is authoritative: forget devices bluez no longer knows
	if (!$partial) {
		delete $bt->{$_} for grep { !$seen{$_} } keys %$bt;
	}
}

# keep the last link rate of configured devices, so their players open at the
# right rate even before the speaker has reconnected (and across restarts)
sub _rememberRate {
	my ($h, $mac, $rate) = @_;
	my $devices = $prefs->get('devices') || {};
	my $dev = $devices->{devKey($h->{id}, $mac)} or return;
	return if ($dev->{rate} || 0) == $rate;
	$dev->{rate} = $rate;
	$prefs->set('devices', $devices);
}

# start/stop/restart squeezelite instances to match prefs and connection state
sub _supervise {
	my $h = shift;
	my $devices = _hostDevices($h);
	my $now = time();
	my %desired;

	for my $mac (keys %$devices) {
		my $dev = $devices->{$mac};
		next unless $dev->{enabled};

		my $state     = $h->{bt}->{$mac} || {};
		my $connected = $state->{connected};

		# keep periodically reconnecting paired devices if asked to
		if (!$connected && $state->{paired} && (my $interval = $prefs->get('reconnectInterval'))) {
			_connect($h, $mac) if $now - ($lastConnect{devKey($h->{id}, $mac)} || 0) >= $interval;
		}

		next unless $prefs->get('alwaysOn') || $connected;
		$desired{$mac} = _playerArgs($h, $mac, $dev);
	}

	return $h->{remote} ? _superviseRemote($h, \%desired) : _superviseLocal($h, \%desired);
}

sub _superviseLocal {
	my ($h, $desired) = @_;
	my $now = time();
	my $procs = $h->{procs};

	_stopLocalPlayer($h, $_) for grep { !$desired->{$_} } keys %$procs;
	return unless $binary;

	for my $mac (keys %$desired) {
		my $cmd = [ $binary, @{$desired->{$mac}} ];
		my $p   = $procs->{$mac};

		if ($p && $p->{proc} && $p->{proc}->alive) {
			if (join("\0", @$cmd) ne join("\0", @{$p->{cmd}})) {
				main::INFOLOG && $log->info("Settings changed, restarting player for $mac");
				_stopLocalPlayer($h, $mac);
				_startLocalPlayer($h, $mac, $cmd);
			}
			next;
		}

		# not running: (re)start, backing off when it keeps dying
		if ($p && $p->{proc}) {
			my $ran = $now - $p->{started};
			$p->{failures} = $ran < 15 ? ($p->{failures} || 0) + 1 : 0;
			$p->{nextTry}  = $now + ($p->{failures} > 2 ? 60 : 3);
			$log->warn("squeezelite for $mac exited after ${ran}s, see " . _logFile($mac)) if $ran < 15;
			$p->{proc} = undef;
		}

		next if $p && $p->{nextTry} && $now < $p->{nextTry};

		_startLocalPlayer($h, $mac, $cmd);
	}
}

# remote agents supervise their own players: send the desired state when it changes
sub _superviseRemote {
	my ($h, $desired) = @_;
	my $json = to_json({ players => $desired });
	return if $h->{pushBusy};
	return if $json eq $h->{pushed} && time() - $h->{lastPush} < $prefs->get('pollInterval');

	$h->{pushBusy} = 1;
	_agent($h, 'POST', '/players', { players => $desired }, 20, sub {
		my ($res, $err) = @_;
		$h->{pushBusy} = 0;
		$h->{lastPush} = time();
		if ($res) {
			main::INFOLOG && $json ne $h->{pushed} && $log->info("[$h->{id}] players: " . join(', ', sort keys %$desired));
			$h->{pushed}  = $json;
			$h->{players} = $res->{players} || {};
		}
		else {
			$h->{error} = $err;
		}
	});
}

sub _playerArgs {
	my ($h, $mac, $dev) = @_;

	my $backend = $prefs->get('backend');
	$backend = 'bluealsa' if $h->{remote} && $backend eq 'pulse';
	my $state  = $h->{bt}->{$mac} || {};
	my $name   = $dev->{name} || $state->{name} || "Bluetooth $mac";
	my $output;

	if ($dev->{output}) {
		($output = $dev->{output}) =~ s/%MAC%/$mac/g;
	}
	elsif ($backend eq 'pulse') {
		$output = 'pulse';
	}
	elsif ($backend eq 'custom') {
		($output = $prefs->get('outputTemplate')) =~ s/%MAC%/$mac/g;
	}
	else {
		$output = "bluealsa:DEV=$mac,PROFILE=a2dp";
	}

	my $server = $h->{remote}
		? ($prefs->get('remoteServer') || $h->{clientIp} || Slim::Utils::Network::serverAddr())
		: ($prefs->get('server') || '127.0.0.1');

	my @args = ('-n', $name, '-m', lc($mac), '-s', $server, '-o', $output);
	push @args, '-f', _logFile($mac) unless $h->{remote};

	push @args, '-C', $prefs->get('idleClose') if $prefs->get('idleClose');
	push @args, '-a', $prefs->get('alsaParams') if $prefs->get('alsaParams');

	# BlueALSA runs the link at one fixed rate: squeezelite must open exactly that
	# rate (ALSA rejects any other) and resample everything else.
	my $linkRate = $state->{rate} || $dev->{rate};
	if ($prefs->get('autoRate') && $linkRate && !$dev->{output}) {
		push @args, '-r', "$linkRate-$linkRate", '-R', 'hE';
	}
	elsif (my $rates = $prefs->get('rates')) {
		# fixed rates skip squeezelite's startup device check, so the player can
		# stay registered while the speaker is off
		push @args, '-r', $rates, '-R', 'hE';
	}

	push @args, '-d', $prefs->get('debugLevel') if $prefs->get('debugLevel');
	push @args, grep { length } split /\s+/, ($prefs->get('extraOpts') || '');

	return \@args;
}

sub _startLocalPlayer {
	my ($h, $mac, $cmd) = @_;

	main::INFOLOG && $log->info("Starting player for $mac: " . join(' ', map { _q($_) } @$cmd));

	# pulse output needs PULSE_SINK for this device: go through the helper
	my @run = (grep { $_ eq 'pulse' } @$cmd) ? ($helper, 'pulse-run', $mac, '--', @$cmd) : @$cmd;

	my $proc = eval { Proc::Background->new(@run) };
	if (!$proc) {
		$log->error("Failed to start squeezelite for $mac: " . ($@ || $!));
		return;
	}

	my $p = $h->{procs}->{$mac} ||= {};
	$p->{proc}    = $proc;
	$p->{cmd}     = $cmd;
	$p->{started} = time();
}

sub _stopLocalPlayer {
	my ($h, $mac) = @_;
	my $p = delete $h->{procs}->{$mac} or return;
	if ($p->{proc} && $p->{proc}->alive) {
		main::INFOLOG && $log->info("Stopping player for $mac");
		$p->{proc}->die;
	}
}

sub _logFile {
	my $mac = shift;
	(my $m = lc $mac) =~ s/://g;
	return catfile(Slim::Utils::OSDetect::dirsFor('log'), "btplayer-$m.log");
}

# ---------------------------------------------------------------- agent HTTP

sub _agent {
	my ($h, $method, $path, $body, $timeout, $cb) = @_;

	my $done = sub {
		my ($res, $err) = @_;
		$cb->($res, $err) if $cb;
	};

	my $http = Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $res = eval { from_json($http->content) };
			return $done->(undef, "bad reply from agent") unless ref $res eq 'HASH';
			return $done->(undef, $res->{error}) if $res->{error};
			$h->{clientIp} = $res->{client_ip} if $res->{client_ip};
			$h->{agentVersion} = $res->{agent} if $res->{agent};
			$done->($res);
		},
		sub {
			my ($http, $error) = @_;
			my $content = eval { from_json($http->content) } || {};
			$error = $content->{error} if $content->{error};
			$error = 'wrong token' if $error && $error =~ /401|bad token/i;
			$log->warn("agent $h->{id}$path: $error");
			$done->(undef, $error || 'no answer');
		},
		{ timeout => $timeout || 30, cache => 0 },
	);

	my @headers = ('X-BTPlayers-Token' => $h->{token});
	if ($method eq 'GET') {
		$http->get($h->{url} . $path, @headers);
	}
	else {
		$http->post($h->{url} . $path, @headers, 'Content-Type' => 'application/json', to_json($body || {}));
	}
}

sub _remoteInfo {
	my $h = shift;
	_agent($h, 'GET', '/info', undef, 15, sub {
		my ($res, $err) = @_;
		$h->{info}  = $res || {};
		$h->{error} = $err || '';
	});
}

# ---------------------------------------------------------------- bluetooth actions

sub queueAction {
	my ($class, $hostId, @action) = @_;
	my $h = $hosts{$hostId} or return;
	my $key = join(' ', @action);
	return if $h->{action} && join(' ', @{$h->{action}}) eq $key;
	return if grep { join(' ', @$_) eq $key } @{$h->{queue}};
	push @{$h->{queue}}, \@action;
	Slim::Utils::Timers::setTimer(undef, time() + 0.1, \&_tick);
}

sub _connect {
	my ($h, $mac) = @_;
	$lastConnect{devKey($h->{id}, $mac)} = time();
	__PACKAGE__->queueAction($h->{id}, 'connect', $mac);
}

# the configured device behind an LMS player, if any
sub _deviceForClient {
	my $client = shift;
	my $mac = uc($client->id);
	my $devices = $prefs->get('devices') || {};
	for my $key (keys %$devices) {
		my ($host, $m) = splitKey($key);
		return ($hosts{$host}, $m, $devices->{$key}) if $m eq $mac && $hosts{$host} && $devices->{$key}->{enabled};
	}
	return;
}

# wake the speaker when one of our players is asked to play
sub _onPlayerEvent {
	my $request = shift;
	my $client  = $request->client || return;
	my ($h, $mac, $dev) = _deviceForClient($client);
	return unless $h;

	my $state = $h->{bt}->{$mac} || {};

	if ($request->isCommand([['power']])) {
		if (!$request->getParam('_newvalue') && $prefs->get('powerOffDisconnect') && $state->{connected}) {
			__PACKAGE__->queueAction($h->{id}, 'disconnect', $mac);
		}
		return;
	}

	return unless $prefs->get('autoConnect');
	return if $request->isCommand([['pause']]) && $request->getParam('_newvalue');
	return if $request->isCommand([['playlist']]) && !$request->isCommand([['playlist'], ['play', 'jump', 'index', 'loadtracks', 'playtracks', 'playalbum', 'resume', 'newsong']]);
	return if $state->{connected};
	return if time() - ($lastConnect{devKey($h->{id}, $mac)} || 0) < 10;

	main::INFOLOG && $log->info("Play requested on $mac [$h->{id}] while disconnected - connecting");
	_connect($h, $mac);
}

# ---------------------------------------------------------------- for the settings page

sub state {
	my $class = shift;
	_syncHosts();

	my $devices = $prefs->get('devices') || {};
	my @hosts;

	for my $h (sort { $a->{remote} <=> $b->{remote} || $a->{id} cmp $b->{id} } values %hosts) {
		my $bt   = $h->{bt};
		my $devs = _hostDevices($h);
		my %all  = map { $_ => 1 } (keys %$bt, keys %$devs);

		my (@known, @discovered);
		for my $mac (sort { lc(($bt->{$a} || {})->{name} || $a) cmp lc(($bt->{$b} || {})->{name} || $b) } keys %all) {
			my $s   = $bt->{$mac} || {};
			my $dev = $devs->{$mac};
			my $running = $h->{remote}
				? ($h->{players}->{$mac} && $h->{players}->{$mac}->{running})
				: ($h->{procs}->{$mac} && $h->{procs}->{$mac}->{proc} && $h->{procs}->{$mac}->{proc}->alive);
			my $row = {
				key       => devKey($h->{id}, $mac),
				mac       => $mac,
				name      => $s->{name} || $mac,
				paired    => $s->{paired},
				connected => $s->{connected},
				audio     => $s->{audio},
				icon      => $s->{icon},
				rate      => $s->{rate},
				enabled   => $dev && $dev->{enabled},
				playerName=> $dev ? $dev->{name} : '',
				output    => $dev ? $dev->{output} : '',
				running   => $running ? 1 : 0,
			};
			if ($s->{paired} || $dev) { push @known, $row } else { push @discovered, $row }
		}

		push @hosts, {
			id         => $h->{id},
			remote     => $h->{remote},
			name       => $h->{name},
			known      => \@known,
			discovered => [ grep { $_->{audio} || $_->{icon} =~ /audio/ || $_->{name} ne $_->{mac} } @discovered ],
			busy       => ($h->{action} || @{$h->{queue}}) ? 1 : 0,
			current    => $h->{action} ? join(' ', @{$h->{action}}) : '',
			queued     => [ map { join(' ', @$_) } @{$h->{queue}} ],
			lastAction => $h->{lastActionDesc},
			lastLog    => $h->{lastActionLog},
			diag       => { %{$h->{diag}} },
			ctrl       => $h->{ctrl},
			error      => $h->{error},
			binary     => $h->{remote} ? ($h->{info}->{squeezelite} ? "agent $h->{agentVersion}: squeezelite $h->{info}->{squeezelite}" : '') : $binaryInfo,
			arch       => $h->{remote} ? ($h->{info}->{arch} ? "$h->{info}->{arch} ($h->{info}->{hostname})" : '') : Slim::Utils::OSDetect::details()->{osArch},
			lmsAddress => $h->{remote} ? ($prefs->get('remoteServer') || $h->{clientIp} || '') : '',
		};
	}

	return {
		hosts   => \@hosts,
		remotes => $prefs->get('remotes') || [],
		busy    => (grep { $_->{busy} } @hosts) ? 1 : 0,
	};
}

sub refreshNow {
	for my $h (values %hosts) {
		$h->{lastPoll} = 0;
		_remoteInfo($h) if $h->{remote};
	}
	Slim::Utils::Timers::setTimer(undef, time() + 0.1, \&_tick);
}

# ---------------------------------------------------------------- utils

sub _slurp {
	my $file = shift;
	open(my $fh, '<', $file) or return '';
	local $/;
	my $data = <$fh>;
	close $fh;
	return $data;
}

sub _q {
	my $s = shift;
	return $s if $s =~ m{^[\w./:=,%+@-]+$};
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

1;
