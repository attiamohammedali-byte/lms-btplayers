package Plugins::BTPlayers::Plugin;

# Bluetooth Players for Lyrion Music Server
# Pairs Bluetooth speakers/headphones through BlueZ and runs one bundled
# squeezelite instance per device, so each one shows up as a Squeezebox player.
#
# This program is free software; you can redistribute it and/or modify
# it under the terms of the GNU General Public License, version 3.

use strict;
use base qw(Slim::Plugin::Base);

use File::Spec::Functions qw(catdir catfile);
use Proc::Background;

use Slim::Utils::Log;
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
	devices           => {},        # MAC => { enabled, name, output }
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
	extraOpts         => '',
	binary            => '',
	debugLevel        => '',
});

$prefs->setValidate({ validator => 'intlimit', low => 0, high => 3600 }, qw(idleClose reconnectInterval));
$prefs->setValidate({ validator => 'intlimit', low => 3, high => 600 }, 'pollInterval');

use constant TICK => 2;

my $basedir;
my $helper;
my $binary;          # squeezelite selected for this machine
my $binaryInfo = ''; # human readable

my %players;         # MAC => { proc, cmd, started, failures, nextTry }
my %bt;              # MAC => { name, paired, trusted, connected, icon, audio }
my %diag;            # key => value from helper
my $ctrl = '';       # controller line
my $statusOk = 0;
my %lastConnect;

my ($statusProc, $statusFile, $lastPoll) = (undef, undef, 0);
my ($actionProc, $actionFile, $action);
my @queue;
my $lastActionLog = '';
my $lastActionDesc = '';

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

	my $cache = preferences('server')->get('cachedir');
	$statusFile = catfile($cache, 'btplayers-status.txt');
	$actionFile = catfile($cache, 'btplayers-action.txt');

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
	_stopPlayer($_) for keys %players;
	$statusProc->die if $statusProc && $statusProc->alive;
	$actionProc->die if $actionProc && $actionProc->alive;
}

# ---------------------------------------------------------------- binaries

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
		# finished status poll?
		if ($statusProc && !$statusProc->alive) {
			_parseStatus(_slurp($statusFile));
			$statusProc = undef;
			$statusOk = 1;
			_supervise();
		}

		# finished action?
		if ($actionProc && !$actionProc->alive) {
			my $out = _slurp($actionFile);
			$lastActionLog = $out;
			main::INFOLOG && $log->info("$lastActionDesc finished:\n$out");
			_parseStatus($out, 1);
			$actionProc = undef;
			$action = undef;
			$lastPoll = 0;   # refresh status right away
		}

		if (!$actionProc && @queue) {
			$action = shift @queue;
			$lastActionDesc = join(' ', @$action);
			$lastActionLog = '';
			main::INFOLOG && $log->info("Bluetooth: $lastActionDesc");
			$actionProc = _runHelper($actionFile, @$action);
		}

		if (!$statusProc && !$actionProc && time() - $lastPoll >= $prefs->get('pollInterval')) {
			$lastPoll = time();
			$statusProc = _runHelper($statusFile, 'status');
		}

		_supervise() if $statusOk;
	};
	$log->error("tick: $@") if $@;

	Slim::Utils::Timers::setTimer(undef, time() + TICK, \&_tick);
}

sub _runHelper {
	my ($file, @args) = @_;
	unlink $file;
	my $cmd = join(' ', map { _q($_) } ('exec', $helper, @args)) . ' > ' . _q($file) . ' 2>&1';
	$cmd =~ s/^'exec'/exec/;
	return Proc::Background->new('/bin/sh', '-c', $cmd);
}

sub _parseStatus {
	my ($text, $partial) = @_;
	return unless defined $text;

	my %seen;
	for my $line (split /\n/, $text) {
		if ($line =~ /^DEV\|([0-9A-F:]{17})\|(\w*)\|(\w*)\|(\w*)\|([^|]*)\|(\w*)\|(.*)$/i) {
			my $mac = uc $1;
			my $oldRate = $bt{$mac} && $bt{$mac}->{connected} ? $bt{$mac}->{rate} : undef;
			$bt{$mac} = {
				rate      => ($4 eq 'yes' ? $oldRate : undef),
				paired    => $2 eq 'yes',
				trusted   => $3 eq 'yes',
				connected => $4 eq 'yes',
				icon      => $5,
				audio     => $6 eq 'yes',
				name      => $7,
			};
			$seen{$mac} = 1;
		}
		elsif ($line =~ /^RATE\|([0-9A-F:]{17})\|(\d+)$/i) {
			$bt{uc $1}->{rate} = $2 if $bt{uc $1};
		}
		elsif ($line =~ /^DIAG\|([^|]+)\|(.*)$/) {
			$diag{$1} = $2;
		}
		elsif ($line =~ /^CTRL\|(.*)$/) {
			$ctrl = $1;
		}
	}

	# a full status poll is authoritative: forget devices bluez no longer knows
	if (!$partial) {
		delete $bt{$_} for grep { !$seen{$_} } keys %bt;
	}
}

# start/stop/restart squeezelite instances to match prefs and connection state
sub _supervise {
	my $devices = $prefs->get('devices') || {};
	my $now = time();

	for my $mac (keys %players) {
		my $dev = $devices->{$mac};
		_stopPlayer($mac) if !$dev || !$dev->{enabled};
	}

	return unless $binary;

	for my $mac (keys %$devices) {
		my $dev = $devices->{$mac};
		next unless $dev->{enabled};

		my $state     = $bt{$mac} || {};
		my $connected = $state->{connected};
		my $want      = $prefs->get('alwaysOn') || $connected;
		my $p         = $players{$mac};

		# keep periodically reconnecting paired devices if asked to
		if (!$connected && $state->{paired} && (my $interval = $prefs->get('reconnectInterval'))) {
			_connect($mac) if $now - ($lastConnect{$mac} || 0) >= $interval;
		}

		if (!$want) {
			_stopPlayer($mac) if $p;
			next;
		}

		my $cmd = _playerCmd($mac, $dev);

		if ($p && $p->{proc} && $p->{proc}->alive) {
			if (join("\0", @$cmd) ne join("\0", @{$p->{cmd}})) {
				main::INFOLOG && $log->info("Settings changed, restarting player for $mac");
				_stopPlayer($mac);
				_startPlayer($mac, $cmd);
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

		_startPlayer($mac, $cmd);
	}
}

sub _playerCmd {
	my ($mac, $dev) = @_;

	my $backend = $prefs->get('backend');
	my $name    = $dev->{name} || ($bt{$mac} && $bt{$mac}->{name}) || "Bluetooth $mac";
	my @pre;
	my $output;

	if ($dev->{output}) {
		($output = $dev->{output}) =~ s/%MAC%/$mac/g;
	}
	elsif ($backend eq 'pulse') {
		$output = 'pulse';
		@pre = ($helper, 'pulse-run', $mac, '--');
	}
	elsif ($backend eq 'custom') {
		($output = $prefs->get('outputTemplate')) =~ s/%MAC%/$mac/g;
	}
	else {
		$output = "bluealsa:DEV=$mac,PROFILE=a2dp";
	}

	my @cmd = (@pre, $binary,
		'-n', $name,
		'-m', lc($mac),
		'-s', $prefs->get('server') || '127.0.0.1',
		'-o', $output,
		'-f', _logFile($mac),
	);

	push @cmd, '-C', $prefs->get('idleClose') if $prefs->get('idleClose');
	push @cmd, '-a', $prefs->get('alsaParams') if $prefs->get('alsaParams');

	# fixed rates skip squeezelite's startup device check, so the player can stay
	# registered while the speaker is off; anything else is resampled by soxr.
	# BlueALSA runs the link at one fixed rate: squeezelite must open exactly that
	# rate (ALSA rejects any other with EINVAL) and resample everything else.
	my $linkRate = $bt{$mac} && $bt{$mac}->{rate};
	if ($prefs->get('autoRate') && $linkRate && !$dev->{output}) {
		push @cmd, '-r', "$linkRate-$linkRate", '-R', 'hE';
	}
	elsif (my $rates = $prefs->get('rates')) {
		push @cmd, '-r', $rates, '-R', 'hE';
	}

	push @cmd, '-d', $prefs->get('debugLevel') if $prefs->get('debugLevel');
	push @cmd, grep { length } split /\s+/, ($prefs->get('extraOpts') || '');

	return \@cmd;
}

sub _startPlayer {
	my ($mac, $cmd) = @_;

	main::INFOLOG && $log->info("Starting player for $mac: " . join(' ', map { _q($_) } @$cmd));

	my $proc = eval { Proc::Background->new(@$cmd) };
	if (!$proc) {
		$log->error("Failed to start squeezelite for $mac: " . ($@ || $!));
		return;
	}

	my $p = $players{$mac} ||= {};
	$p->{proc}    = $proc;
	$p->{cmd}     = $cmd;
	$p->{started} = time();
}

sub _stopPlayer {
	my $mac = shift;
	my $p = delete $players{$mac} or return;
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

# ---------------------------------------------------------------- bluetooth actions

sub queueAction {
	my ($class, @action) = @_;
	my $key = join(' ', @action);
	return if $action && join(' ', @$action) eq $key;
	return if grep { join(' ', @$_) eq $key } @queue;
	push @queue, \@action;
	Slim::Utils::Timers::setTimer(undef, time() + 0.1, \&_tick);
}

sub _connect {
	my $mac = shift;
	$lastConnect{$mac} = time();
	__PACKAGE__->queueAction('connect', $mac);
}

# wake the speaker when one of our players is asked to play
sub _onPlayerEvent {
	my $request = shift;
	my $client  = $request->client || return;
	my $mac     = uc($client->id);

	my $devices = $prefs->get('devices') || {};
	my $dev     = $devices->{$mac};
	return unless $dev && $dev->{enabled};

	if ($request->isCommand([['power']])) {
		if (!$request->getParam('_newvalue') && $prefs->get('powerOffDisconnect') && $bt{$mac} && $bt{$mac}->{connected}) {
			__PACKAGE__->queueAction('disconnect', $mac);
		}
		return;
	}

	return unless $prefs->get('autoConnect');
	return if $request->isCommand([['pause']]) && $request->getParam('_newvalue');
	return if $request->isCommand([['playlist']]) && !$request->isCommand([['playlist'], ['play', 'jump', 'index', 'loadtracks', 'playtracks', 'playalbum', 'resume', 'newsong']]);
	return if $bt{$mac} && $bt{$mac}->{connected};
	return if time() - ($lastConnect{$mac} || 0) < 10;

	main::INFOLOG && $log->info("Play requested on $mac while disconnected - connecting");
	_connect($mac);
}

# ---------------------------------------------------------------- for the settings page

sub state {
	my $devices = $prefs->get('devices') || {};
	my %all = map { $_ => 1 } (keys %bt, keys %$devices);

	my (@known, @discovered);
	for my $mac (sort { lc(($bt{$a} || {})->{name} || $a) cmp lc(($bt{$b} || {})->{name} || $b) } keys %all) {
		my $s   = $bt{$mac} || {};
		my $dev = $devices->{$mac};
		my $p   = $players{$mac};
		my $row = {
			mac       => $mac,
			name      => $s->{name} || $mac,
			paired    => $s->{paired},
			connected => $s->{connected},
			trusted   => $s->{trusted},
			audio     => $s->{audio},
			icon      => $s->{icon},
			configured=> $dev ? 1 : 0,
			enabled   => $dev && $dev->{enabled},
			playerName=> $dev ? $dev->{name} : '',
			output    => $dev ? $dev->{output} : '',
			running   => ($p && $p->{proc} && $p->{proc}->alive) ? 1 : 0,
			rate      => $s->{rate},
			log       => _logFile($mac),
		};
		if ($s->{paired} || $dev) { push @known, $row } else { push @discovered, $row }
	}

	return {
		known      => \@known,
		discovered => [ grep { $_->{audio} || $_->{icon} =~ /audio/ || $_->{name} ne $_->{mac} } @discovered ],
		busy       => ($action || @queue) ? 1 : 0,
		current    => $action ? join(' ', @$action) : '',
		queued     => [ map { join(' ', @$_) } @queue ],
		lastAction => $lastActionDesc,
		lastLog    => $lastActionLog,
		diag       => { %diag },
		ctrl       => $ctrl,
		binary     => $binaryInfo,
		arch       => Slim::Utils::OSDetect::details()->{osArch},
	};
}

sub refreshNow { $lastPoll = 0; Slim::Utils::Timers::setTimer(undef, time() + 0.1, \&_tick); }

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
