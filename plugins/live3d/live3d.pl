#############################################################################
# live3d - publish localhost JSON/WebSocket snapshots for Spectator 3D,
#          and open Map 3D inside wxstart (like Map 2D).
#############################################################################
package OpenKore::Plugins::live3d;

use strict;
use warnings;
use IO::Socket::INET;
use Plugins;
use Globals qw(
	$char $field $net %config %monsters %players %npcs %items %portals
	%spells %venderLists %buyerLists %statusName $accountID
	$interface $messageSender
);
use Network;
use Utils qw( calcPosition timeOut );
use Log qw( message warning error );
use Commands;
use AI;
use Translation qw( T TF );
use Skill;

Plugins::register( 'live3d', 'localhost 3D spectator state', \&onUnload );

# Capture at load time โ€” Plugins::current_plugin_folder is cleared after do().
my $PLUGIN_DIR = $Plugins::current_plugin_folder || '';
if ( !$PLUGIN_DIR && $INC{'OpenKore/Plugins/live3d.pm'} ) {
	# unlikely path
} elsif ( !$PLUGIN_DIR ) {
	# Derive from this file when possible (normal plugins/live3d/live3d.pl layout).
	eval {
		require File::Basename;
		require File::Spec;
		my $here = ( caller(0) )[1];
		$PLUGIN_DIR = File::Basename::dirname($here) if $here;
	};
}

my $hooks = Plugins::addHooks(
	[ 'start'               => \&onStart ],
	[ 'start3'              => \&onStart3 ],
	[ 'mainLoop_pre'        => \&onMainLoop ],
	[ 'packet_attack'       => \&onPacketAttack ],
	[ 'packet_skilluse'     => \&onPacketSkillUse ],
	[ 'monster_disappeared' => \&onMonsterDisappeared ],
	[ 'packet_pubMsg'       => \&onPacketPubMsg ],
	[ 'packet_selfChat'     => \&onPacketSelfChat ],
	[ 'packet_partyMsg'     => \&onPacketPartyMsg ],
	[ 'packet_guildMsg'     => \&onPacketGuildMsg ],
	[ 'packet_clanMsg'      => \&onPacketGuildMsg ],
	[ 'packet/emotion'      => \&onPacketEmotionRaw ],
);

my $cmdHooks = Commands::register(
	[ 'live3d', 'open / status 3D spectator state', \&cmdLive3d ],
);

my $server;
my $port = 17950;
my $bind = '127.0.0.1';
my $jsonCache = '{"ok":false,"fresh":false,"state":null}';
my $buildTimeout = { time => 0, timeout => 0.2 };
my $acceptBudget = 6;
my $menuAdded = 0;
my @wsClients;    # list of { sock => IO::Socket, buf => '' }
my $viewerModLoaded = 0;
my $depsSpawnedAt   = 0;
my @damageQueue;  # hit / die / chat / emote / skill events for Spectator
my $damageSeq    = 0;
my $damageDirty  = 0;
my $MAX_DAMAGE_Q = 64;

sub onUnload {
	Plugins::delHooks($hooks) if $hooks;
	Commands::unregister($cmdHooks) if $cmdHooks;
	for my $c (@wsClients) {
		eval { close $c->{sock} if $c->{sock}; };
	}
	@wsClients = ();
	close $server if $server;
	undef $server;
	eval {
		require Live3D::WxViewer;
		Live3D::WxViewer::closeViewer();
	};
}

sub onStart {
	$port = int( $config{live3d_port} || 17950 );
	$bind = $config{live3d_bind} || '127.0.0.1';
	startServer();
}

sub onStart3 {
	addWxMenu();
}

sub addWxMenu {
	return if $menuAdded;
	return unless $interface
		&& eval { $interface->isa('Interface::Wx') }
		&& $interface->{viewMenu}
		&& $interface->can('addMenu');
	$interface->addMenu(
		$interface->{viewMenu},
		T('Map &3D') . "\tCtrl-Shift-M",
		sub { openMap3D(); },
		T('Open Map and cover it with live 3D spectator')
	);
	$menuAdded = 1;
	message "[live3d] View โ’ Map 3D (Ctrl-Shift-M) โ€” Map dock + 3D window\n", 'success';

	# Ctrl-M also opens 3D window when Map is shown.
	eval {
		loadWxViewer(1);
		Live3D::WxViewer::hookMapDock($interface);
		1;
	};
}

sub startServer {
	return if $server;
	$server = IO::Socket::INET->new(
		LocalAddr => $bind,
		LocalPort => $port,
		Proto     => 'tcp',
		Listen    => 16,
		Reuse     => 1,
		Blocking  => 0,
	);
	unless ($server) {
		error "[live3d] cannot bind $bind:$port โ€” $@\n";
		return;
	}
	message "[live3d] state on http://$bind:$port/state  ws://$bind:$port/ws\n", 'success';
}

sub cmdLive3d {
	my ( undef, $args ) = @_;
	$args = '' unless defined $args;
	$args =~ s/^\s+|\s+$//g;
	if ( $args eq '' || $args eq 'status' ) {
		my $ok = $server ? 'up' : 'down';
		message "[live3d] server=$ok http://$bind:$port/state ws://$bind:$port/ws clients="
			. scalar(@wsClients) . "\n", 'list';
		if ( $char && $field ) {
			my $pos = calcPosition($char);
			message sprintf(
				"[live3d] map=%s pos=%s,%s\n",
				( $field->baseName || '?' ),
				( $pos->{x} // '?' ),
				( $pos->{y} // '?' )
			), 'list';
		} else {
			message "[live3d] not in-game yet\n", 'list';
		}
		return;
	}
	if ( $args eq 'open' || $args eq 'view' || $args eq 'map' ) {
		openMap3D();
		return;
	}
	message "Usage: live3d [status|open]\n", 'list';
}

sub openMap3D {
	ensureViewerDeps();
	addWxMenu();

	my $isWx = $interface && eval { $interface->isa('Interface::Wx') };
	unless ($isWx) {
		warning "[live3d] need wxstart (Wx) to upgrade Map 2D โ’ 3D\n";
		return;
	}

	eval {
		loadWxViewer(1);
		Live3D::WxViewer::openViewer($interface);
		1;
	} or do {
		my $err = $@ || 'unknown';
		$err =~ s/\s+/ /g;
		error "[live3d] Map 3D failed: $err\n";
		error "[live3d] pluginDir=$PLUGIN_DIR\n";
	};
}

sub loadWxViewer {
	my ($force) = @_;
	return if $viewerModLoaded && !$force;
	require File::Spec;
	require File::Basename;

	my $dir = $PLUGIN_DIR;
	my @candidates;
	push @candidates, $dir if $dir;
	if ( $ENV{INTERPRETER} && -f $ENV{INTERPRETER} ) {
		push @candidates,
			File::Spec->catdir( File::Basename::dirname( $ENV{INTERPRETER} ), 'plugins', 'live3d' );
	}
	push @candidates, File::Spec->catdir( 'plugins', 'live3d' );

	$dir = undef;
	for my $c (@candidates) {
		next unless $c && -d $c;
		next unless -f File::Spec->catfile( $c, 'Live3D', 'WxViewer.pm' );
		$dir = $c;
		last;
	}
	die "live3d plugin folder not found (need Live3D/WxViewer.pm)\n" unless $dir;

	my $pm = File::Spec->catfile( $dir, 'Live3D', 'WxViewer.pm' );
	unshift @INC, $dir unless grep { $_ eq $dir } @INC;
	delete $INC{$pm};
	delete $INC{'Live3D/WxViewer.pm'};
	do $pm;
	die "WxViewer compile error: $@" if $@;
	die "Live3D::WxViewer::openViewer missing after loading $pm\n"
		unless defined &Live3D::WxViewer::openViewer;

	$PLUGIN_DIR      = $dir;
	$viewerModLoaded = 1;
	message "[live3d] loaded WxViewer from $dir\n", 'success';
}

sub launchEdgeStandalone {
	ensureViewerDeps();
	my $url = viewerUrl();
	my $edge = findEdge();
	if ( $edge && $^O =~ /MSWin32/i ) {
		my $profile = $ENV{LOCALAPPDATA}
			? "$ENV{LOCALAPPDATA}\\SuperKore\\jodoo-live3d-profile"
			: '';
		my $cmd = '"' . $edge . '"';
		$cmd .= " --user-data-dir=\"$profile\"" if $profile;
		$cmd .= " --app=\"$url\" --disable-features=TranslateUI";
		message "[live3d] opening Edge app: $url\n", 'success';
		eval {
			require Win32::Process;
			my $CREATE_NO_WINDOW = 0x08000000;
			my $proc;
			Win32::Process::Create( $proc, $edge, $cmd, 0, $CREATE_NO_WINDOW, '.' );
			1;
		} or do {
			eval {
				require Win32;
				my $pid;
				Win32::Spawn( $edge, $cmd, $pid );
				1;
			};
		};
		return;
	}
	warning "[live3d] cannot find Edge โ€” open $url manually\n";
}

sub viewerUrl {
	my $port = int( $config{live3d_vite_port} || 5820 );
	return "http://127.0.0.1:$port/applications/browser-examples/live3d.html";
}

sub findEdge {
	my @cands = (
		$ENV{'ProgramFiles(x86)'}
		? $ENV{'ProgramFiles(x86)'} . '\\Microsoft\\Edge\\Application\\msedge.exe'
		: (),
		$ENV{ProgramFiles}
		? $ENV{ProgramFiles} . '\\Microsoft\\Edge\\Application\\msedge.exe'
		: (),
	);
	for my $p (@cands) {
		return $p if $p && -f $p;
	}
	return undef;
}

sub findViewerBat {
	require File::Spec;
	require Cwd;
	my @candidates;
	if ( $ENV{INTERPRETER} && -f $ENV{INTERPRETER} ) {
		require File::Basename;
		push @candidates, File::Spec->catfile(
			File::Basename::dirname( $ENV{INTERPRETER} ),
			'เธเธญเธ”เธนเธเธญเธ—.bat'
		);
	}
	my $cwd = eval { Cwd::getcwd() } || '';
	push @candidates, File::Spec->catfile( $cwd, 'เธเธญเธ”เธนเธเธญเธ—.bat' ) if $cwd;
	for my $p (@candidates) {
		return $p if $p && -f $p;
	}
	return undef;
}

sub ensureViewerDeps {
	my $grfPort  = int( $config{live3d_grf_port}  || 5800 );
	my $vitePort = int( $config{live3d_vite_port} || 5820 );
	my $gv = $config{live3d_gameview}
		|| do {
			require File::Spec;
			File::Spec->catdir( $PLUGIN_DIR || '.', '..', '..', '..', 'gameview' );
		};
	return if portOpen( '127.0.0.1', $grfPort ) && portOpen( '127.0.0.1', $vitePort );

	# Debounce โ€” never spam cmd/powershell every Map click.
	my $now = time;
	return if $depsSpawnedAt && ( $now - $depsSpawnedAt ) < 45;
	$depsSpawnedAt = $now;

	my $mjs = $gv . '\\start-live3d-deps.mjs';
	unless ( -f $mjs ) {
		warning "[live3d] missing $mjs โ€” start GRF/Vite manually\n";
		return;
	}

	my $node = findNodeExe();
	unless ($node) {
		warning "[live3d] node.exe not found โ€” cannot start deps silently\n";
		return;
	}

	message "[live3d] starting viewer deps quietly (GRF :$grfPort / Vite :$vitePort)\n", 'success';
	eval {
		require Win32::Process;
		my $CREATE_NO_WINDOW = 0x08000000;
		my $DETACHED         = 0x00000008;
		my $proc;
		Win32::Process::Create(
			$proc,
			$node,
			'"' . $node . '" "' . $mjs . '"',
			0,
			$CREATE_NO_WINDOW | $DETACHED,
			$gv
		);
		1;
	} or do {
		# Last resort: Win32::Spawn (still no cmd.exe wrapper)
		eval {
			require Win32;
			my $pid;
			Win32::Spawn( $node, '"' . $node . '" "' . $mjs . '"', $pid );
			1;
		};
	};
}

sub findNodeExe {
	my @cands = (
		'C:\\Program Files\\nodejs\\node.exe',
		'C:\\Program Files (x86)\\nodejs\\node.exe',
	);
	if ( $ENV{PATH} ) {
		for my $dir ( split /;/, $ENV{PATH} ) {
			next unless $dir;
			push @cands, $dir . '\\node.exe';
		}
	}
	for my $p (@cands) {
		return $p if $p && -f $p;
	}
	# `where` flashes console โ€” skip.
	return undef;
}

sub portOpen {
	my ( $host, $p ) = @_;
	my $s = IO::Socket::INET->new(
		PeerAddr => $host,
		PeerPort => $p,
		Proto    => 'tcp',
		Timeout  => 0.35,
	);
	return 0 unless $s && $s->connected;
	close $s;
	return 1;
}

sub actorIdToGid {
	my ($id) = @_;
	return 0 unless defined $id && length($id) >= 4;
	my $gid = 0;
	eval { $gid = unpack( 'V', $id ); };
	return 0 + $gid;
}

sub pushDamageEvent {
	my (%e) = @_;
	$damageSeq++;
	push @damageQueue, {
		id    => 0 + $damageSeq,
		kind  => $e{kind} // 'hit',
		src   => 0 + ( $e{src}   // 0 ),
		tgt   => 0 + ( $e{tgt}   // 0 ),
		dmg   => 0 + ( $e{dmg}   // 0 ),
		type  => 0 + ( $e{type}  // 0 ),
		skill => 0 + ( $e{skill} // 0 ),
		text  => '' . ( $e{text} // '' ),
		chan  => '' . ( $e{chan} // '' ),
	};
	while ( @damageQueue > $MAX_DAMAGE_Q ) {
		shift @damageQueue;
	}
	$damageDirty = 1;
}

sub onPacketAttack {
	my ( undef, $args ) = @_;
	return unless $args && ref($args) eq 'HASH';
	pushDamageEvent(
		kind => 'hit',
		src  => actorIdToGid( $args->{sourceID} ),
		tgt  => actorIdToGid( $args->{targetID} ),
		dmg  => 0 + ( $args->{dmg} // 0 ),
		type => 0 + ( $args->{type} // 0 ),
	);
}

sub onPacketSkillUse {
	my ( undef, $args ) = @_;
	return unless $args && ref($args) eq 'HASH';
	my $dmg   = 0 + ( $args->{damage} // 0 );
	my $skill = 0 + ( $args->{skillID} // 0 );
	my $src   = actorIdToGid( $args->{sourceID} );
	my $tgt   = actorIdToGid( $args->{targetID} );
	pushDamageEvent(
		kind  => 'skill',
		src   => $src,
		tgt   => $tgt || $src,
		dmg   => $dmg,
		type  => 0,
		skill => $skill,
	);
	if ( $dmg > 0 ) {
		pushDamageEvent(
			kind  => 'hit',
			src   => $src,
			tgt   => $tgt,
			dmg   => $dmg,
			type  => 0,
			skill => $skill,
		);
	}
}

sub onMonsterDisappeared {
	my ( undef, $args ) = @_;
	return unless $args && ref($args) eq 'HASH';
	my $monster = $args->{monster} or return;
	# type==1 death sets {dead}; teleport / out-of-sight should not play DIE.
	return unless $monster->{dead};
	pushDamageEvent(
		kind => 'die',
		tgt  => actorIdToGid( $monster->{ID} ),
		src  => 0,
		dmg  => 0,
		type => 1,
	);
}

sub pushChatBubble {
	my ( $id, $text, $chan ) = @_;
	$text = '' unless defined $text;
	$text =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f]//g;
	$text =~ s/^\s+|\s+$//g;
	return unless length($text);
	if ( length($text) > 120 ) {
		$text = substr( $text, 0, 117 ) . '...';
	}
	my $gid = actorIdToGid($id);
	$gid = actorIdToGid($accountID) if !$gid && $accountID && defined $id && $id eq $accountID;
	pushDamageEvent(
		kind => 'chat',
		src  => $gid,
		tgt  => $gid,
		text => $text,
		chan => $chan // 'c',
	);
}

sub onPacketPubMsg {
	my ( undef, $args ) = @_;
	return unless $args;
	pushChatBubble( $args->{pubID}, $args->{pubMsg} // $args->{Msg}, 'c' );
}

sub onPacketSelfChat {
	my ( undef, $args ) = @_;
	return unless $args;
	my $msg = $args->{msg} // $args->{Msg} // '';
	pushChatBubble( $accountID, $msg, 'c' );
}

sub onPacketPartyMsg {
	my ( undef, $args ) = @_;
	return unless $args;
	my $id = findActorIdByName( $args->{MsgUser} ) || $accountID;
	pushChatBubble( $id, $args->{Msg} // $args->{msg}, 'p' );
}

sub onPacketGuildMsg {
	my ( undef, $args ) = @_;
	return unless $args;
	my $id = findActorIdByName( $args->{MsgUser} ) || $accountID;
	pushChatBubble( $id, $args->{Msg} // $args->{msg}, 'g' );
}

sub findActorIdByName {
	my ($name) = @_;
	return undef unless defined $name && $name ne '';
	if ( $char ) {
		my $selfName = eval { $char->name } || $char->{name} || '';
		return $accountID if $selfName ne '' && $selfName eq $name;
	}
	for my $ID ( keys %players ) {
		my $p = $players{$ID} or next;
		my $n = eval { $p->name } || '';
		return $ID if $n ne '' && $n eq $name;
	}
	return undef;
}

sub onPacketEmotionRaw {
	my ( undef, $args ) = @_;
	return unless $args && defined $args->{type};
	pushDamageEvent(
		kind => 'emote',
		src  => actorIdToGid( $args->{ID} ),
		tgt  => actorIdToGid( $args->{ID} ),
		type => 0 + $args->{type},
	);
}

sub onMainLoop {
	startServer() unless $server;
	return unless $server;

	my $hasClients = @wsClients ? 1 : 0;
	$buildTimeout->{timeout} = $hasClients ? 0.05 : 0.25;

	if ( $damageDirty || timeOut($buildTimeout) ) {
		$damageDirty = 0;
		$buildTimeout->{time} = time;
		$jsonCache = buildPayloadJson();
		pushWsAll($jsonCache) if $hasClients;
	}

	for ( 1 .. $acceptBudget ) {
		my $client = $server->accept();
		last unless $client;
		eval { handleNewClient($client); 1; } or do {
			my $err = $@ || 'unknown';
			$err =~ s/\s+/ /g;
			eval { close $client; };
		};
	}

	pumpWsClients();
}

sub handleNewClient {
	my ($client) = @_;
	$client->blocking(1);
	$client->timeout(1);
	my $req = '';
	while ( $req !~ /\r\n\r\n/ ) {
		my $buf = '';
		my $n = $client->sysread( $buf, 2048 );
		last if !defined $n || $n <= 0;
		$req .= $buf;
		last if length($req) > 16384;
	}
	my ($method, $path) = $req =~ m{^(\w+)\s+(\S+)};
	$method ||= 'GET';
	$path   ||= '/';
	$path =~ s/\?.*//;

	my $upgrade = ( $req =~ /Upgrade:\s*websocket/i ) ? 1 : 0;
	my ($wsKey) = $req =~ /Sec-WebSocket-Key:\s*(\S+)/i;

	if ( $upgrade && $wsKey && ( $path eq '/ws' || $path eq '/state' || $path eq '/' ) ) {
		acceptWebSocket( $client, $wsKey );
		return;
	}

	if ( $method eq 'OPTIONS' ) {
		sendRaw( $client, 204, 'text/plain', '' );
		close $client;
		return;
	}

	if ( $path eq '/' || $path eq '/health' ) {
		sendRaw(
			$client, 200, 'application/json; charset=utf-8',
			'{"ok":true,"service":"live3d","ws":"ws://' . $bind . ':' . $port . '/ws","cmd":"/cmd"}'
		);
		close $client;
		return;
	}

	if ( $path eq '/state' || $path eq '/api/live3d-state' ) {
		sendRaw( $client, 200, 'application/json; charset=utf-8', $jsonCache );
		close $client;
		return;
	}

	if ( ( $path eq '/cmd' || $path eq '/api/live3d-cmd' )
		&& ( $method eq 'POST' || $method eq 'GET' ) )
	{
		my $body = '';
		if ( $method eq 'POST' ) {
			my ($clen) = $req =~ /Content-Length:\s*(\d+)/i;
			$clen = int( $clen || 0 );
			my ($hdrEnd) = $req =~ /\r\n\r\n(.*)\z/s;
			$body = defined $hdrEnd ? $hdrEnd : '';
			while ( length($body) < $clen ) {
				my $buf = '';
				my $n = $client->sysread( $buf, $clen - length($body) );
				last if !defined $n || $n <= 0;
				$body .= $buf;
			}
			$body = substr( $body, 0, $clen ) if $clen;
		} else {
			my ($q) = $req =~ m{^\w+\s+\S+\?(\S+)};
			$body = $q || '';
		}
		my $result = handleCmdRequest( $method, $body, $req );
		sendRaw( $client, 200, 'application/json; charset=utf-8', encode_json($result) );
		close $client;
		return;
	}

	sendRaw( $client, 404, 'application/json; charset=utf-8', '{"ok":false,"error":"not_found"}' );
	close $client;
}

# Click-to-control from the 3D spectator (localhost only).
sub handleCmdRequest {
	my ( $method, $body, $req ) = @_;
	my %p;

	if ( $method eq 'GET' && $body ) {
		for my $pair ( split /&/, $body ) {
			my ( $k, $v ) = split /=/, $pair, 2;
			next unless defined $k;
			$k =~ s/\+/ /g;
			$v = '' unless defined $v;
			$v =~ s/\+/ /g;
			$k =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
			$v =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
			$p{$k} = $v;
		}
	} else {
		%p = %{ parse_json_object($body) || {} };
	}

	my $op = lc( $p{op} || $p{cmd} || $p{action} || '' );
	$op =~ s/^\s+|\s+$//g;
	unless ($op) {
		return { ok => \0, error => 'missing_op', usage => 'move|attack|stop|talk|chat|pick' };
	}

	unless ( $net && $net->getState() == Network::IN_GAME && $char && $field ) {
		return { ok => \0, error => 'not_in_game' };
	}

	if ( $op eq 'move' || $op eq 'walk' || $op eq 'goto' ) {
		my $x = int( $p{x} // -1 );
		my $y = int( $p{y} // -1 );
		my $map = $p{map} || $field->baseName;
		unless ( $x >= 0 && $y >= 0 ) {
			return { ok => \0, error => 'bad_coords' };
		}
		eval {
			AI::clear(qw/move route mapRoute/);
			message TF( "[live3d] walk โ’ %s (%d,%d)\n", $map, $x, $y ), 'success';
			main::ai_route(
				$map, $x, $y,
				attackOnRoute     => 1,
				noSitAuto         => 1,
				notifyUponArrival => 1,
			);
			1;
		} or do {
			my $err = $@ || 'route_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'move', x => $x, y => $y, map => $map };
	}

	if ( $op eq 'attack' || $op eq 'a' ) {
		my $gid = int( $p{gid} || $p{id} || 0 );
		my $x   = int( $p{x} // -1 );
		my $y   = int( $p{y} // -1 );
		my $mon = findMonsterByGid($gid);
		if ( !$mon && $x >= 0 && $y >= 0 ) {
			$mon = findNearestMonster( $x, $y, 3 );
		}
		unless ($mon) {
			return { ok => \0, error => 'monster_not_found', gid => $gid };
		}
		eval {
			main::attack( $mon->{ID} );
			message TF( "[live3d] attack โ’ %s\n", $mon->name ), 'success';
			1;
		} or do {
			my $err = $@ || 'attack_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		my $mgid = 0;
		eval { $mgid = unpack( 'V', $mon->{ID} ); };
		return {
			ok   => \1,
			op   => 'attack',
			gid  => 0 + $mgid,
			name => scalar( eval { $mon->name } || '' ),
		};
	}

	if ( $op eq 'stop' || $op eq 'as' ) {
		eval {
			AI::clear(qw/move route mapRoute attack/);
			$char->sendAttackStop if $char && $char->can('sendAttackStop');
			message "[live3d] stop\n", 'success';
			1;
		};
		return { ok => \1, op => 'stop' };
	}

	if ( $op eq 'talk' || $op eq 'npc' ) {
		my $gid = int( $p{gid} || $p{id} || 0 );
		my $npc = findNpcByGid($gid);
		unless ($npc) {
			return { ok => \0, error => 'npc_not_found', gid => $gid };
		}
		my $binID = $npc->{binID};
		eval {
			Commands::run("talk $binID");
			1;
		} or do {
			return { ok => \0, error => ( $@ || 'talk_failed' ) };
		};
		return { ok => \1, op => 'talk', binID => 0 + ( $binID // 0 ) };
	}

	if ( $op eq 'pick' || $op eq 'take' || $op eq 'get' || $op eq 'loot' ) {
		my $gid = int( $p{gid} || $p{id} || 0 );
		my $x   = int( $p{x} // -1 );
		my $y   = int( $p{y} // -1 );
		my $item = findItemByGid($gid);
		if ( !$item && $x >= 0 && $y >= 0 ) {
			$item = findNearestItem( $x, $y, 2 );
		}
		unless ($item) {
			return { ok => \0, error => 'item_not_found', gid => $gid };
		}
		unless ( $messageSender && $messageSender->can('sendTake') ) {
			return { ok => \0, error => 'no_message_sender' };
		}
		eval {
			$messageSender->sendTake( $item->{ID} );
			message TF( "[live3d] pick โ’ %s\n", $item->{name} || $item->{nameID} || '?' ), 'success';
			1;
		} or do {
			my $err = $@ || 'pick_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		my $igid = 0;
		eval { $igid = unpack( 'V', $item->{ID} ); };
		return {
			ok     => \1,
			op     => 'pick',
			gid    => 0 + $igid,
			nameID => 0 + ( $item->{nameID} // 0 ),
			name   => '' . ( $item->{name} // '' ),
		};
	}

	if ( $op eq 'chat' || $op eq 'c' || $op eq 'p' || $op eq 'g' || $op eq 'bg' ) {
		my $text = $p{text} // $p{msg} // $p{message} // '';
		$text =~ s/^\s+|\s+$//g;
		unless ( length($text) ) {
			return { ok => \0, error => 'empty_chat' };
		}
		# Body may arrive as UTF-8 bytes from the browser.
		eval {
			require Encode;
			$text = Encode::decode( 'UTF-8', $text ) unless Encode::is_utf8($text);
			1;
		};
		# Strip control chars; keep unicode.
		$text =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f]//g;
		if ( length($text) > 180 ) {
			$text = substr( $text, 0, 180 );
		}
		my $chan = $op;
		$chan = 'c' if $chan eq 'chat';
		my $safe = $text;
		$safe =~ s/"/'/g;
		eval {
			Commands::run("$chan $safe");
			message TF( "[live3d] chat(%s): %s\n", $chan, $text ), 'success';
			1;
		} or do {
			my $err = $@ || 'chat_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'chat', channel => $chan, text => $text };
	}

	return { ok => \0, error => 'unknown_op', op => $op };
}

sub findMonsterByGid {
	my ($gid) = @_;
	return undef unless $gid;
	for my $ID ( keys %monsters ) {
		my $g = 0;
		eval { $g = unpack( 'V', $ID ) if length($ID) >= 4; };
		return $monsters{$ID} if $g && $g == $gid;
	}
	return undef;
}

sub findNpcByGid {
	my ($gid) = @_;
	return undef unless $gid;
	for my $ID ( keys %npcs ) {
		my $g = 0;
		eval { $g = unpack( 'V', $ID ) if length($ID) >= 4; };
		return $npcs{$ID} if $g && $g == $gid;
	}
	return undef;
}

sub findItemByGid {
	my ($gid) = @_;
	return undef unless $gid;
	for my $ID ( keys %items ) {
		my $g = 0;
		eval { $g = unpack( 'V', $ID ) if length($ID) >= 4; };
		return $items{$ID} if $g && $g == $gid;
	}
	return undef;
}

sub findNearestItem {
	my ( $x, $y, $maxDist ) = @_;
	$maxDist = 2 unless defined $maxDist;
	my $best;
	my $bestD2 = $maxDist * $maxDist + 0.01;
	for my $ID ( keys %items ) {
		my $it = $items{$ID} or next;
		my $p = $it->{pos} || $it->{pos_to} || {};
		my $dx = ( $p->{x} // 0 ) - $x;
		my $dy = ( $p->{y} // 0 ) - $y;
		my $d2 = $dx * $dx + $dy * $dy;
		if ( $d2 <= $bestD2 ) {
			$bestD2 = $d2;
			$best   = $it;
		}
	}
	return $best;
}

sub findNearestMonster {
	my ( $x, $y, $maxDist ) = @_;
	$maxDist = 3 unless defined $maxDist;
	my $best;
	my $bestD2 = $maxDist * $maxDist + 0.01;
	for my $ID ( keys %monsters ) {
		my $m = $monsters{$ID} or next;
		my $p = calcPosition($m) || $m->{pos_to} || $m->{pos} || {};
		my $dx = ( $p->{x} // 0 ) - $x;
		my $dy = ( $p->{y} // 0 ) - $y;
		my $d2 = $dx * $dx + $dy * $dy;
		if ( $d2 <= $bestD2 ) {
			$bestD2 = $d2;
			$best   = $m;
		}
	}
	return $best;
}

sub parse_json_object {
	my ($s) = @_;
	return {} unless defined $s && $s =~ /\S/;
	$s =~ s/^\s+|\s+$//g;
	return {} unless $s =~ /^\{/;
	# Minimal object parser for flat string/number/bool values (no nested objects).
	my %out;
	while ( $s =~ /"([^"\\]+)"\s*:\s*(true|false|null|-?\d+(?:\.\d+)?|"((?:\\.|[^"\\])*)")/g ) {
		my ( $k, $raw, $str ) = ( $1, $2, $3 );
		if ( $raw eq 'true' ) {
			$out{$k} = 1;
		} elsif ( $raw eq 'false' || $raw eq 'null' ) {
			$out{$k} = 0;
		} elsif ( $raw =~ /^-?\d/ ) {
			$out{$k} = 0 + $raw;
		} else {
			my $v = $str;
			$v =~ s/\\n/\n/g;
			$v =~ s/\\r/\r/g;
			$v =~ s/\\t/\t/g;
			$v =~ s/\\"/"/g;
			$v =~ s/\\\\/\\/g;
			$out{$k} = $v;
		}
	}
	return \%out;
}

sub acceptWebSocket {
	my ( $client, $key ) = @_;
	my $accept = wsAcceptKey($key);
	my $hdr =
		  "HTTP/1.1 101 Switching Protocols\r\n"
		. "Upgrade: websocket\r\n"
		. "Connection: Upgrade\r\n"
		. "Sec-WebSocket-Accept: $accept\r\n"
		. "\r\n";
	print $client $hdr;
	$client->blocking(0);
	push @wsClients, { sock => $client, buf => '' };
	# send current snapshot immediately
	eval { wsSendText( $client, $jsonCache ); };
	message "[live3d] WebSocket client connected (" . scalar(@wsClients) . ")\n", 'success';
}

sub wsAcceptKey {
	my ($key) = @_;
	my $guid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
	my $digest;
	eval {
		require Digest::SHA;
		$digest = Digest::SHA::sha1( $key . $guid );
		1;
	} or do {
		# Digest::SHA::PurePerl fallback path via OpenKore OTP bundle if needed
		eval {
			require Digest::SHA;
			$digest = Digest::SHA::sha1( $key . $guid );
		};
	};
	unless ($digest) {
		error "[live3d] Digest::SHA required for WebSocket\n";
		return '';
	}
	require MIME::Base64;
	my $b64 = MIME::Base64::encode_base64( $digest, '' );
	return $b64;
}

sub wsSendText {
	my ( $sock, $text ) = @_;
	return unless $sock;
	$text = '' unless defined $text;
	my $len = length($text);
	my $frame;
	if ( $len < 126 ) {
		$frame = pack( 'CC', 0x81, $len ) . $text;
	} elsif ( $len < 65536 ) {
		$frame = pack( 'CCn', 0x81, 126, $len ) . $text;
	} else {
		# 64-bit length, high 32 = 0
		$frame = pack( 'CCNN', 0x81, 127, 0, $len ) . $text;
	}
	my $n = syswrite( $sock, $frame );
	die "ws write failed" unless defined $n;
}

sub pushWsAll {
	my ($payload) = @_;
	my @keep;
	for my $c (@wsClients) {
		my $ok = eval { wsSendText( $c->{sock}, $payload ); 1; };
		if ($ok) {
			push @keep, $c;
		} else {
			eval { close $c->{sock}; };
		}
	}
	@wsClients = @keep;
}

sub pumpWsClients {
	my @keep;
	for my $c (@wsClients) {
		my $sock = $c->{sock};
		unless ($sock) { next; }
		my $buf = '';
		my $n = sysread( $sock, $buf, 4096 );
		if ( defined $n && $n == 0 ) {
			# closed
			eval { close $sock; };
			next;
		}
		if ( defined $n && $n > 0 ) {
			$c->{buf} .= $buf;
			my $alive = eval { drainWsClient($c); 1; };
			unless ($alive) {
				eval { close $sock; };
				next;
			}
		}
		push @keep, $c;
	}
	@wsClients = @keep;
}

# Returns false if client should be dropped.
sub drainWsClient {
	my ($c) = @_;
	while ( length( $c->{buf} ) >= 2 ) {
		my $b0 = ord( substr( $c->{buf}, 0, 1 ) );
		my $b1 = ord( substr( $c->{buf}, 1, 1 ) );
		my $opcode = $b0 & 0x0f;
		my $masked = ( $b1 & 0x80 ) ? 1 : 0;
		my $len    = $b1 & 0x7f;
		my $off    = 2;
		if ( $len == 126 ) {
			return 1 if length( $c->{buf} ) < 4;
			$len = unpack( 'n', substr( $c->{buf}, 2, 2 ) );
			$off = 4;
		} elsif ( $len == 127 ) {
			return 1 if length( $c->{buf} ) < 10;
			my ( $hi, $lo ) = unpack( 'NN', substr( $c->{buf}, 2, 8 ) );
			$len = $lo;    # ignore hi for our small frames
			$off = 10;
		}
		my $maskOff = $off;
		$off += 4 if $masked;
		return 1 if length( $c->{buf} ) < $off + $len;
		my $payload = substr( $c->{buf}, $off, $len );
		if ($masked) {
			my $mask = substr( $c->{buf}, $maskOff, 4 );
			my $out  = '';
			for my $i ( 0 .. length($payload) - 1 ) {
				$out .= chr( ord( substr( $payload, $i, 1 ) ) ^ ord( substr( $mask, $i % 4, 1 ) ) );
			}
			$payload = $out;
		}
		substr( $c->{buf}, 0, $off + $len ) = '';

		if ( $opcode == 0x8 ) {    # close
			return 0;
		}
		if ( $opcode == 0x9 ) {    # ping โ’ pong
			my $frame = pack( 'CC', 0x8A, length($payload) ) . $payload;
			syswrite( $c->{sock}, $frame );
		}
		# ignore text/binary from client
	}
	return 1;
}

sub sendRaw {
	my ( $client, $code, $ctype, $body ) = @_;
	$body = '' unless defined $body;
	my $status = $code == 200 ? 'OK' : $code == 204 ? 'No Content' : $code == 404 ? 'Not Found' : 'Error';
	my $len = length($body);
	my $hdr =
		  "HTTP/1.1 $code $status\r\n"
		. "Content-Type: $ctype\r\n"
		. "Content-Length: $len\r\n"
		. "Access-Control-Allow-Origin: *\r\n"
		. "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
		. "Access-Control-Allow-Headers: *\r\n"
		. "Cache-Control: no-store\r\n"
		. "Connection: close\r\n"
		. "\r\n";
	print $client $hdr;
	print $client $body if $len;
}

sub buildPayloadJson {
	unless ( $net && $net->getState() == Network::IN_GAME && $char && $field ) {
		return '{"ok":true,"fresh":false,"bridge":{"connected":false,"port":'
			. int($port)
			. '},"state":null}';
	}

	my $pos = calcPosition($char);
	my $cx  = $pos ? ( $pos->{x} // 0 ) : 0;
	my $cy  = $pos ? ( $pos->{y} // 0 ) : 0;
	my $map = $field->baseName || '';
	my $w   = eval { $field->width() }  || 0;
	my $h   = eval { $field->height() } || 0;
	my $near = int( $config{live3d_near} || 24 );

	my %state = (
		map       => $map,
		w         => 0 + $w,
		h         => 0 + $h,
		char      => actorHash( $char, 'char' ),
		monsters  => [],
		players   => [],
		npcs      => [],
		items     => [],
		portals   => [],
		spells    => [],
		skills    => [],
		inventory => [],
		buffs     => [],
		activity  => activityHash(),
		damages   => [ @damageQueue ],
	);

	if ($pos) {
		$state{char}{x} = 0 + $cx;
		$state{char}{y} = 0 + $cy;
	}

	$state{monsters}  = nearestActors( \%monsters, 'monster', $cx, $cy, $near );
	$state{players}   = nearestActors( \%players,  'player',  $cx, $cy, $near );
	$state{npcs}      = nearestActors( \%npcs,     'npc',     $cx, $cy, int( $near / 2 ) || 12 );
	$state{items}     = nearestActors( \%items,    'item',    $cx, $cy, $near );
	$state{portals}   = nearestActors( \%portals,  'portal',  $cx, $cy, int( $near / 2 ) || 12 );
	$state{spells}    = collectGroundSpells( $cx, $cy, $near );
	$state{skills}    = collectBotSkills();
	$state{inventory} = collectInventory();
	$state{buffs}     = collectBuffs();

	my $payload = {
		ok     => \1,
		fresh  => \1,
		bridge => {
			connected => \1,
			port      => 0 + $port,
			source    => 'openkore-live3d',
			ws        => \1,
		},
		state => \%state,
		ts    => time(),
	};
	return encode_json($payload);
}

sub nearestActors {
	my ( $hash, $kind, $cx, $cy, $limit ) = @_;
	$limit = 24 unless $limit && $limit > 0;
	my @list;
	for my $ID ( keys %$hash ) {
		my $a = $hash->{$ID} or next;
		# Hide all shop / buying-store characters from the 3D view.
		if ( $kind eq 'player' ) {
			next if $venderLists{$ID};
			next if $buyerLists{$ID};
		}
		my $h = actorHash( $a, $kind );
		my $dx = ( $h->{x} // 0 ) - $cx;
		my $dy = ( $h->{y} // 0 ) - $cy;
		$h->{_d2} = $dx * $dx + $dy * $dy;
		push @list, $h;
	}
	@list = sort { $a->{_d2} <=> $b->{_d2} } @list;
	if ( @list > $limit ) {
		@list = @list[ 0 .. $limit - 1 ];
	}
	for my $h (@list) {
		delete $h->{_d2};
	}
	return \@list;
}

sub collectGroundSpells {
	my ( $cx, $cy, $near ) = @_;
	$near = 24 unless $near && $near > 0;
	my $near2 = $near * $near;
	my @list;
	for my $ID ( keys %spells ) {
		my $s = $spells{$ID} or next;
		my $x = 0 + ( $s->{pos}{x} // $s->{pos_to}{x} // 0 );
		my $y = 0 + ( $s->{pos}{y} // $s->{pos_to}{y} // 0 );
		my $dx = $x - $cx;
		my $dy = $y - $cy;
		next if ( $dx * $dx + $dy * $dy ) > $near2;
		my $gid = actorIdToGid($ID);
		my $src = actorIdToGid( $s->{sourceID} );
		push @list, {
			id   => 0 + $gid,
			gid  => 0 + $gid,
			src  => 0 + $src,
			type => 0 + ( $s->{type} // 0 ),
			x    => $x,
			y    => $y,
			vis  => ( $s->{isVisible} ? 1 : 0 ),
		};
	}
	return \@list;
}

sub collectBotSkills {
	my @out;
	my %seen;
	my @prefixes = qw(
		attackSkillSlot
		useSelf_skill
		partySkill
		usePartySkill
		attackComboSlot
		monsterSkill
	);
	for my $prefix (@prefixes) {
		for ( my $i = 0 ; $i < 64 ; $i++ ) {
			my $key = "${prefix}_$i";
			last unless exists $config{$key};
			my $raw = $config{$key};
			next unless defined $raw && $raw =~ /\S/;
			my $lvl = 0 + ( $config{"${key}_lvl"} // $config{"${prefix}_$i" . '_lvl'} // 0 );
			my ( $idn, $name, $handle ) = ( 0, $raw, '' );
			eval {
				my $sk = Skill->new( auto => $raw );
				$idn    = 0 + ( $sk->getIDN()    // 0 );
				$name   = '' . ( $sk->getName()   // $raw );
				$handle = '' . ( $sk->getHandle() // '' );
				1;
			};
			my $uniq = $idn > 0 ? "id:$idn" : "n:" . lc($name);
			next if $seen{$uniq}++;
			push @out, {
				id     => 0 + $idn,
				name   => $name,
				handle => $handle,
				lvl    => 0 + $lvl,
				slot   => $key,
				group  => $prefix,
			};
		}
	}
	return \@out;
}

sub collectInventory {
	my @out;
	return \@out unless $char && $char->can('inventory');
	my $inv;
	eval { $inv = $char->inventory; 1; };
	return \@out unless $inv;
	my $items;
	eval { $items = $inv->getItems(); 1; };
	return \@out unless $items && ref($items) eq 'ARRAY';
	my $n = 0;
	for my $it (@$items) {
		last if $n >= 48;
		next unless $it;
		my $nameID = 0 + ( $it->{nameID} // 0 );
		next unless $nameID;
		push @out, {
			id         => $nameID,
			nameID     => $nameID,
			name       => '' . ( $it->{name} // '' ),
			amount     => 0 + ( $it->{amount} // 1 ),
			equipped   => ( $it->{equipped} ? 1 : 0 ),
			identified  => ( $it->{identified} ? 1 : 0 ),
			binID      => 0 + ( $it->{binID} // 0 ),
		};
		$n++;
	}
	return \@out;
}

sub collectBuffs {
	my @out;
	return \@out unless $char && $char->{statuses} && ref( $char->{statuses} ) eq 'HASH';
	for my $handle ( sort keys %{ $char->{statuses} } ) {
		next unless $handle;
		my $st = $char->{statuses}{$handle};
		my $name = $statusName{$handle} || $handle;
		$name =~ s/^EFST_//;
		push @out, {
			id   => '' . $handle,
			name => '' . $name,
			tick => 0 + ( ( ref($st) eq 'HASH' && $st->{tick} ) ? $st->{tick} : 0 ),
		};
		last if @out >= 32;
	}
	return \@out;
}

sub activityHash {
	my ( $status, $target ) = ( 'idle', '' );
	eval {
		if ( AI::inQueue('attack') ) {
			$status = 'attacking';
			my $idx = AI::findAction('attack');
			if ( defined $idx ) {
				my $args = AI::args($idx);
				if ( $args && $args->{ID} && $monsters{ $args->{ID} } ) {
					$target = $monsters{ $args->{ID} }->name || '';
				}
			}
		} elsif ( AI::is( 'route', 'mapRoute', 'move' )
			|| AI::inQueue('route')
			|| AI::inQueue('mapRoute')
			|| AI::inQueue('move') )
		{
			$status = 'moving';
		}
		1;
	};
	return {
		ai     => $status,
		action => $status eq 'attacking' ? 'attack' : ( $status eq 'moving' ? 'walk' : '' ),
		target => $target,
	};
}

sub actorHash {
	my ( $actor, $kind ) = @_;
	return {} unless $actor;
	my $p = calcPosition($actor);
	$p ||= $actor->{pos_to} || $actor->{pos} || {};
	my $gid = 0;
	eval {
		$gid = unpack( 'V', $actor->{ID} ) if defined $actor->{ID} && length( $actor->{ID} ) >= 4;
	};

	if ( $kind eq 'item' ) {
		my $name = '' . ( $actor->{name} // '' );
		my $nameID = 0 + ( $actor->{nameID} // 0 );
		return {
			id         => 0 + $gid,
			gid        => 0 + $gid,
			x          => 0 + ( $p->{x} // 0 ),
			y          => 0 + ( $p->{y} // 0 ),
			n          => $name,
			name       => $name,
			nameId     => $nameID,
			nameID     => $nameID,
			itemId     => $nameID,
			amount     => 0 + ( $actor->{amount} // 1 ),
			count      => 0 + ( $actor->{amount} // 1 ),
			identified => ( $actor->{identified} ? 1 : 0 ),
		};
	}

	my $job = $actor->{jobID};
	$job = $actor->{nameID} if !defined $job && $kind eq 'monster';
	$job = 45 if $kind eq 'portal' && !defined $job;
	$job = 0 unless defined $job;
	my $name = '';
	eval { $name = $actor->name; 1; };
	$name = '' unless defined $name;
	my $dir = 0;
	$dir = $actor->{look}{body} if $actor->{look} && defined $actor->{look}{body};
	my %h = (
		id          => 0 + $gid,
		gid         => 0 + $gid,
		x           => 0 + ( $p->{x} // 0 ),
		y           => 0 + ( $p->{y} // 0 ),
		dir         => 0 + $dir,
		n           => $name,
		name        => $name,
		jobId       => 0 + $job,
		jobID       => 0 + $job,
		sex         => 0 + ( $actor->{sex} // 0 ),
		hair        => 0 + ( $actor->{hair_style} // 1 ),
		head        => 0 + ( $actor->{hair_style} // 1 ),
		hairColor   => 0 + ( $actor->{hair_color} // 0 ),
		headPalette => 0 + ( $actor->{hair_color} // 0 ),
	);
	if ( $kind eq 'char' || $kind eq 'player' ) {
		$h{weapon}      = 0 + ( $actor->{weapon} // 0 );
		$h{shield}      = 0 + ( $actor->{shield} // 0 );
		$h{accessory}   = 0 + ( ( $actor->{headgear} && $actor->{headgear}{top} ) || $actor->{head_top} || 0 );
		$h{accessory2}  = 0 + ( ( $actor->{headgear} && $actor->{headgear}{mid} ) || $actor->{head_mid} || 0 );
		$h{accessory3}  = 0 + ( ( $actor->{headgear} && $actor->{headgear}{low} ) || $actor->{head_bottom} || 0 );
		$h{robe}        = 0 + ( $actor->{robe} // 0 );
		$h{bodyPalette} = 0 + ( $actor->{clothes_color} // 0 );
		$h{clothesColor} = 0 + ( $actor->{clothes_color} // 0 );
	}
	if ( $kind eq 'char' ) {
		$h{hp}    = 0 + ( $actor->{hp} // 0 );
		$h{hpmax} = 0 + ( $actor->{hp_max} // 0 );
		$h{sp}    = 0 + ( $actor->{sp} // 0 );
		$h{spmax} = 0 + ( $actor->{sp_max} // 0 );
		$h{blv}   = 0 + ( $actor->{lv} // 0 );
		$h{jlv}   = 0 + ( $actor->{lv_job} // 0 );
		$h{sit}   = ( $actor->{sitting} ? 1 : 0 );
		$h{job}   = $name;
	}
	if ( $kind eq 'monster' && defined $actor->{nameID} ) {
		$h{nameId} = 0 + $actor->{nameID};
		$h{nameID} = 0 + $actor->{nameID};
		$h{jobId}  = 0 + $actor->{nameID};
		$h{jobID}  = 0 + $actor->{nameID};
	}
	if ( $kind eq 'portal' ) {
		$h{jobId} = 45;
		$h{jobID} = 45;
	}
	return \%h;
}

sub encode_json {
	my ($v) = @_;
	return _json_value($v);
}

sub _json_value {
	my ($v) = @_;
	return 'null' unless defined $v;
	my $r = ref($v);
	if ( $r eq 'HASH' ) {
		my @parts;
		for my $k ( sort keys %$v ) {
			push @parts, _json_string($k) . ':' . _json_value( $v->{$k} );
		}
		return '{' . join( ',', @parts ) . '}';
	}
	if ( $r eq 'ARRAY' ) {
		return '[' . join( ',', map { _json_value($_) } @$v ) . ']';
	}
	if ( $r eq 'SCALAR' ) {
		return ${$v} ? 'true' : 'false';
	}
	if ( looks_like_number($v) && $v !~ /^0\d/ && $v !~ /\s/ ) {
		return 0 + $v;
	}
	return _json_string($v);
}

sub looks_like_number {
	my ($v) = @_;
	return 0 if ref($v);
	return 1 if $v =~ /^-?\d+(?:\.\d+)?$/;
	return 0;
}

sub _json_string {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/\\/\\\\/g;
	$s =~ s/"/\\"/g;
	$s =~ s/\r/\\r/g;
	$s =~ s/\n/\\n/g;
	$s =~ s/\t/\\t/g;
	$s =~ s/([\x00-\x1f])/sprintf('\\u%04x', ord($1))/ge;
	$s =~ s/([^\x20-\x7e])/sprintf('\\u%04x', ord($1))/ge;
	return '"' . $s . '"';
}

1;

