#############################################################################
# roplayBridge - publish localhost JSON state + accept /cmd control requests
#                for RoPlay-PC (and any other localhost dashboard). This is
#                the state/cmd half of the old "live3d" plugin, with the
#                WebSocket server and the wxstart 3D-viewer launcher removed.
#                Registry file / port / JSON schema are kept byte-identical
#                to live3d so RoPlay needs zero changes.
#############################################################################
package OpenKore::Plugins::roplayBridge;

use strict;
use warnings;
use IO::Socket::INET;
use Plugins;
use Globals qw(
	$char $field $net %config %monsters %players %npcs %items %portals
	%spells %venderLists %buyerLists %statusName %jobs_lut $accountID
	$interface $messageSender %talk %ai_v
	@ai_seq
);
use Network;
use Utils qw( calcPosition timeOut );
use Log qw( message warning error );
use Commands;
use AI;
use Translation qw( T TF );
use Skill;

Plugins::register( 'roplayBridge', 'localhost state + cmd bridge for RoPlay', \&onUnload );

# Capture at load time — Plugins::current_plugin_folder is cleared after do().
my $PLUGIN_DIR = $Plugins::current_plugin_folder || '';
if ( !$PLUGIN_DIR ) {
	# Derive from this file when possible (normal plugins/roplayBridge/roplayBridge.pl layout).
	eval {
		require File::Basename;
		require File::Spec;
		my $here = ( caller(0) )[1];
		$PLUGIN_DIR = File::Basename::dirname($here) if $here;
	};
}

my $hooks = Plugins::addHooks(
	[ 'start'               => \&onStart ],
	[ 'mainLoop_pre'        => \&onMainLoop ],
	[ 'packet_attack'       => \&onPacketAttack ],
	[ 'packet_skilluse'     => \&onPacketSkillUse ],
	[ 'monster_disappeared' => \&onMonsterDisappeared ],
	[ 'packet_pubMsg'       => \&onPacketPubMsg ],
	[ 'packet_selfChat'     => \&onPacketSelfChat ],
	[ 'packet_partyMsg'     => \&onPacketPartyMsg ],
	[ 'packet_guildMsg'     => \&onPacketGuildMsg ],
	[ 'packet_clanMsg'      => \&onPacketGuildMsg ],
	[ 'packet_privMsg'      => \&onPacketPrivMsg ],
	[ 'packet/emotion'      => \&onPacketEmotionRaw ],
);

my $cmdHooks = Commands::register(
	[ 'roplaybridge', 'status of the RoPlay state/cmd bridge', \&cmdLive3d ],
);

my $server;
my $port = 17950;
my $bind = '127.0.0.1';
my $portAuto = 1;
my $serverRetryAt = 0;
my $registryFile = '';
my $registryTimeout = { time => 0, timeout => 1 };
my $jsonCache = '{"ok":false,"fresh":false,"state":null}';
my $buildTimeout = { time => 0, timeout => 0.25 };
my $acceptBudget = 6;
my @damageQueue;  # hit / die / chat / emote / skill events for the dashboard
my $damageSeq    = 0;
my $damageDirty  = 0;
my $MAX_DAMAGE_Q = 64;
my $lastMove = { time => 0, map => '', x => undef, y => undef };

sub onUnload {
	Plugins::delHooks($hooks) if $hooks;
	Commands::unregister($cmdHooks) if $cmdHooks;
	close $server if $server;
	undef $server;
	removeRegistry();
}

sub onStart {
	$portAuto = !( defined $config{live3d_port} && int($config{live3d_port}) > 0 );
	$port = int( $config{live3d_port} || $config{live3d_port_base} || 17950 );
	$bind = $config{live3d_bind} || '127.0.0.1';
	$serverRetryAt = 0;
	startServer();
}

sub startServer {
	return if $server;
	my $now = time;
	return if $serverRetryAt && $now < $serverRetryAt;
	my $basePort = $port;
	my @candidates = $portAuto ? ( $basePort .. $basePort + 99 ) : ($basePort);
	for my $candidate (@candidates) {
		my $socket = IO::Socket::INET->new(
			LocalAddr => $bind,
			LocalPort => $candidate,
			Proto     => 'tcp',
			Listen    => 16,
			Reuse     => 0,
			Blocking  => 0,
		);
		if ($socket) {
			$server = $socket;
			$port = $candidate;
			last;
		}
	}
	unless ($server) {
		# A busy port should not spam the wxstart log on every main-loop tick.
		$serverRetryAt = $now + 5;
		error "[live3d] cannot bind $bind:$port — $@\n";
		return;
	}
	$serverRetryAt = 0;
	message "[roplayBridge] state on http://$bind:$port/state  cmd on http://$bind:$port/cmd\n", 'success';
	writeRegistry();
}

sub safeInstanceId {
	my ($value) = @_;
	$value = '' unless defined $value;
	$value =~ s/[^A-Za-z0-9_.-]+/_/g;
	$value =~ s/^_+|_+$//g;
	return substr( $value, 0, 64 );
}

sub currentInstanceId {
	my $configured = safeInstanceId( $config{live3d_id} );
	return $configured if $configured ne '';
	if ($char) {
		my $name = safeInstanceId( $char->{name} || 'character' );
		my $raw  = $char->{charID} || $accountID || '';
		my $hex  = $raw ne '' ? unpack( 'H*', $raw ) : '';
		$hex = substr( $hex, 0, 16 );
		return safeInstanceId( $name . ( $hex ne '' ? "-$hex" : "-$$" ) );
	}
	return "wx-$$";
}

sub registryDirectory {
	my $dir = $config{live3d_registry_dir} || '';
	if ( $dir eq '' && $ENV{LOCALAPPDATA} ) {
		$dir = $ENV{LOCALAPPDATA} . '\\SuperKore\\live3d-bridges';
	}
	if ( $dir eq '' ) {
		$dir = $PLUGIN_DIR . '\\runtime\\live3d-bridges';
	}
	eval {
		require File::Path;
		File::Path::make_path($dir) unless -d $dir;
	};
	return $dir;
}

sub removeRegistry {
	return unless $registryFile;
	eval { unlink $registryFile if -f $registryFile; };
	$registryFile = '';
}

sub writeRegistry {
	return unless $server;
	my $id = currentInstanceId();
	my $dir = registryDirectory();
	return unless $id && $dir && -d $dir;
	my $file = $dir . '\\bridge-' . $id . '.json';
	if ( $registryFile && $registryFile ne $file ) {
		eval { unlink $registryFile if -f $registryFile; };
	}
	$registryFile = $file;
	my $map = $field ? ( $field->baseName || '' ) : '';
	my $jobID = $char ? int( $char->{jobID} || 0 ) : 0;
	my $payload = {
		id        => $id,
		name      => ( $char ? ( $char->{name} || $id ) : $id ),
		job       => ( defined $jobs_lut{$jobID} ? $jobs_lut{$jobID} : "$jobID" ),
		jobID     => $jobID,
		map       => $map,
		pid       => 0 + $$,
		port      => 0 + $port,
		stateUrl  => "http://127.0.0.1:$port/state",
		wsUrl     => "ws://127.0.0.1:$port/ws",
		updatedAt => time(),
		source    => 'openkore-live3d',
	};
	my $tmp = $file . ".$$.tmp";
	if ( open my $fh, '>', $tmp ) {
		binmode $fh;
		print {$fh} encode_json($payload);
		close $fh;
		rename $tmp, $file or unlink $tmp;
	}
}

sub cmdLive3d {
	my ( undef, $args ) = @_;
	$args = '' unless defined $args;
	$args =~ s/^\s+|\s+$//g;
	my $ok = $server ? 'up' : 'down';
	message "[roplayBridge] server=$ok http://$bind:$port/state cmd=http://$bind:$port/cmd\n", 'list';
	if ( $char && $field ) {
		my $pos = calcPosition($char);
		message sprintf(
			"[roplayBridge] map=%s pos=%s,%s\n",
			( $field->baseName || '?' ),
			( $pos->{x} // '?' ),
			( $pos->{y} // '?' )
		), 'list';
	} else {
		message "[roplayBridge] not in-game yet\n", 'list';
	}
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
		user  => '' . ( $e{user} // '' ),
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

sub onPacketPrivMsg {
	my ( undef, $args ) = @_;
	return unless $args;
	my $user = $args->{privMsgUser} // $args->{MsgUser} // '';
	my $text = $args->{privMsg} // $args->{Msg} // '';
	$user =~ s/[\x00-\x1f]//g;
	$user =~ s/^\s+|\s+$//g;
	return unless length($user) && length($text);
	$text =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f]//g;
	$text =~ s/^\s+|\s+$//g;
	$text = substr( $text, 0, 117 ) . '...' if length($text) > 120;
	pushDamageEvent(
		kind => 'chat',
		src  => 0,
		tgt  => 0,
		text => $text,
		chan => 'pm',
		user => $user,
	);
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
	if ( timeOut($registryTimeout) ) {
		$registryTimeout->{time} = time;
		writeRegistry();
	}

	if ( $damageDirty || timeOut($buildTimeout) ) {
		$damageDirty = 0;
		$buildTimeout->{time} = time;
		$jsonCache = buildPayloadJson();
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

	if ( $method eq 'OPTIONS' ) {
		sendRaw( $client, 204, 'text/plain', '' );
		close $client;
		return;
	}

	if ( $path eq '/' || $path eq '/health' ) {
		sendRaw(
			$client, 200, 'application/json; charset=utf-8',
			'{"ok":true,"service":"roplayBridge","state":"/state","cmd":"/cmd"}'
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
		return { ok => \0, error => 'missing_op', usage => 'move|attack|stop|ai_auto|ai_manual|ai_pause|emergency_stop|talk|chat|pm|pick' };
	}

	unless ( $net && $net->getState() == Network::IN_GAME && $char && $field ) {
		return { ok => \0, error => 'not_in_game' };
	}

	if ( $op eq 'move' || $op eq 'walk' || $op eq 'goto' ) {
		my $x = int( $p{x} // -1 );
		my $y = int( $p{y} // -1 );
		my $currentMap = $field->baseName || '';
		my $map = $p{map} || $currentMap;
		unless ( $x >= 0 && $y >= 0 ) {
			return { ok => \0, error => 'bad_coords' };
		}
		# The 3D view can be one frame behind during a map change. Never route
		# the bot using a click from the previous map.
		if ( $currentMap ne '' && $map ne $currentMap ) {
			return {
				ok => \0, error => 'map_mismatch',
				map => $currentMap, requestedMap => $map,
			};
		}
		my $now = time;
		my $duplicateWindow = ( int( $config{live3d_duplicate_move_ms} || 650 ) / 1000 );
		if (
			$lastMove->{map} eq $map
			&& defined $lastMove->{x} && $lastMove->{x} == $x
			&& defined $lastMove->{y} && $lastMove->{y} == $y
			&& ( $now - $lastMove->{time} ) < $duplicateWindow
		) {
			return { ok => \1, op => 'move', ignored => 'duplicate', x => $x, y => $y, map => $map };
		}
		eval {
			AI::clear(qw/move route mapRoute/);
			message TF( "[live3d] walk → %s (%d,%d)\n", $map, $x, $y ), 'success';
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
		$lastMove = { time => $now, map => $map, x => $x, y => $y };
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
			message TF( "[live3d] attack → %s\n", $mon->name ), 'success';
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

	if ( $op eq 'ai_auto' || $op eq 'auto' || $op eq 'resume' ) {
		eval {
			Commands::run('ai auto');
			1;
		} or do {
			my $err = $@ || 'ai_auto_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'ai_auto', mode => 'auto' };
	}

	if ( $op eq 'ai_manual' || $op eq 'manual' ) {
		eval { Commands::run('ai manual'); 1; } or do {
			my $err = $@ || 'ai_manual_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'ai_manual', mode => 'manual' };
	}

	if ( $op eq 'ai_pause' || $op eq 'pause' || $op eq 'ai_off' ) {
		eval { Commands::run('ai off'); 1; } or do {
			my $err = $@ || 'ai_pause_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'ai_pause', mode => 'off' };
	}

	if ( $op eq 'emergency_stop' || $op eq 'estop' || $op eq 'ai_clear' ) {
		eval {
			Commands::run('ai off');
			Commands::run('ai clear');
			$char->sendAttackStop if $char && $char->can('sendAttackStop');
			1;
		} or do {
			my $err = $@ || 'emergency_stop_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'emergency_stop', mode => 'off', cleared => \1 };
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

	if ( $op eq 'talk_continue' || $op eq 'talk-cont' || $op eq 'npc_continue' ) {
		my $id = $talk{ID} || $ai_v{'npc_talk'}{'ID'};
		return { ok => \0, error => 'no_active_dialog' } unless $id;
		return { ok => \0, error => 'no_message_sender' }
			unless $messageSender && $messageSender->can('sendTalkContinue');
		eval { $messageSender->sendTalkContinue($id); 1; } or do {
			my $err = $@ || 'talk_continue_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'talk_continue' };
	}

	if ( $op eq 'talk_response' || $op eq 'talk-resp' || $op eq 'npc_response' ) {
		my $id = $talk{ID} || $ai_v{'npc_talk'}{'ID'};
		return { ok => \0, error => 'no_active_dialog' } unless $id;
		my $responses = $talk{responses};
		return { ok => \0, error => 'no_dialog_responses' }
			unless ref($responses) eq 'ARRAY' && @$responses;
		my $index = int( $p{index} // $p{response} // -1 );
		return { ok => \0, error => 'bad_response_index', index => $index }
			if $index < 0 || $index > $#$responses;
		return { ok => \0, error => 'no_message_sender' }
			unless $messageSender && $messageSender->can('sendTalkResponse');
		eval {
			# OpenKore appends a synthetic Cancel Chat entry as the final option.
			if ( $index == $#$responses && $messageSender->can('sendTalkCancel') ) {
				$messageSender->sendTalkCancel($id);
			} else {
				$messageSender->sendTalkResponse( $id, $index + 1 );
			}
			1;
		} or do {
			my $err = $@ || 'talk_response_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'talk_response', index => $index };
	}

	if ( $op eq 'talk_number' || $op eq 'talk-num' || $op eq 'npc_number' ) {
		my $id = $talk{ID} || $ai_v{'npc_talk'}{'ID'};
		return { ok => \0, error => 'no_active_dialog' } unless $id;
		my $value = $p{value} // $p{number};
		return { ok => \0, error => 'bad_number' }
			unless defined $value && "$value" =~ /^-?\d+$/;
		$value = int($value);
		return { ok => \0, error => 'no_message_sender' }
			unless $messageSender && $messageSender->can('sendTalkNumber');
		eval { $messageSender->sendTalkNumber( $id, $value ); 1; } or do {
			my $err = $@ || 'talk_number_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'talk_number', value => $value };
	}

	if ( $op eq 'talk_text' || $op eq 'npc_text' ) {
		my $id = $talk{ID} || $ai_v{'npc_talk'}{'ID'};
		return { ok => \0, error => 'no_active_dialog' } unless $id;
		my $text = $p{text} // $p{value} // '';
		eval {
			require Encode;
			$text = Encode::decode( 'UTF-8', $text ) unless Encode::is_utf8($text);
			1;
		};
		$text =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f]//g;
		$text = substr( $text, 0, 120 ) if length($text) > 120;
		return { ok => \0, error => 'empty_talk_text' } unless length($text);
		return { ok => \0, error => 'no_message_sender' }
			unless $messageSender && $messageSender->can('sendTalkText');
		eval { $messageSender->sendTalkText( $id, $text ); 1; } or do {
			my $err = $@ || 'talk_text_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'talk_text', text => $text };
	}

	if ( $op eq 'talk_close' || $op eq 'npc_close' ) {
		my $id = $talk{ID} || $ai_v{'npc_talk'}{'ID'};
		return { ok => \0, error => 'no_active_dialog' } unless $id;
		return { ok => \0, error => 'no_message_sender' }
			unless $messageSender && $messageSender->can('sendTalkCancel');
		eval { $messageSender->sendTalkCancel($id); 1; } or do {
			my $err = $@ || 'talk_close_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'talk_close' };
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
			message TF( "[live3d] pick → %s\n", $item->{name} || $item->{nameID} || '?' ), 'success';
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

	if ( $op eq 'pm' || $op eq 'whisper' || $op eq 'private_message' ) {
		my $user = $p{user} // $p{target} // $p{name} // '';
		my $text = $p{text} // $p{msg} // $p{message} // '';
		$user =~ s/[\x00-\x1f]//g;
		$user =~ s/^\s+|\s+$//g;
		$text =~ s/^\s+|\s+$//g;
		return { ok => \0, error => 'missing_pm_user' } unless length($user);
		return { ok => \0, error => 'empty_chat' } unless length($text);
		eval {
			require Encode;
			$user = Encode::decode( 'UTF-8', $user ) unless Encode::is_utf8($user);
			$text = Encode::decode( 'UTF-8', $text ) unless Encode::is_utf8($text);
			1;
		};
		$user = substr( $user, 0, 24 ) if length($user) > 24;
		$text =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f]//g;
		$text = substr( $text, 0, 180 ) if length($text) > 180;
		return { ok => \0, error => 'no_message_sender' }
			unless $messageSender && $messageSender->can('sendPrivateMsg');
		eval { $messageSender->sendPrivateMsg( $user, $text ); 1; } or do {
			my $err = $@ || 'pm_failed';
			$err =~ s/\s+/ /g;
			return { ok => \0, error => $err };
		};
		return { ok => \1, op => 'pm', user => $user, text => $text };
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
		botId     => currentInstanceId(),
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
		dialog    => npcDialogHash(),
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
			botId     => currentInstanceId(),
			source    => 'openkore-live3d',
			ws        => \0,
		},
		state => \%state,
		ts    => time(),
	};
	return encode_json($payload);
}

sub npcDialogHash {
	my $mode = $ai_v{'npc_talk'}{'talk'} || '';
	my $active = ( scalar keys %talk ) || $mode =~ /^(?:initiated|next|select|number|text)$/;
	return { active => \0, mode => ( $mode || 'closed' ) } unless $active;

	my $rawID = $talk{ID} || $ai_v{'npc_talk'}{'ID'} || '';
	my $gid = actorIdToGid($rawID);
	my $name = 'NPC';
	if ($gid) {
		my $npc = findNpcByGid($gid);
		$name = scalar( eval { $npc->name } || $npc->{name} || 'NPC' ) if $npc;
	}
	my $message = defined $talk{msg} ? "$talk{msg}" : '';
	$message =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f]//g;
	$message = substr( $message, 0, 4000 ) if length($message) > 4000;
	my @responses;
	if ( ref( $talk{responses} ) eq 'ARRAY' ) {
		@responses = map {
			my $text = defined $_ ? "$_" : '';
			$text =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f]//g;
			$text = substr( $text, 0, 240 ) if length($text) > 240;
			$text;
		} @{ $talk{responses} };
	}
	return {
		active    => \1,
		mode      => $mode || 'initiated',
		gid       => 0 + $gid,
		name      => $name,
		message   => $message,
		responses => \@responses,
	};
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
	my $modeCode = AI::state();
	my $mode = $modeCode == AI::AUTO() ? 'auto'
		: $modeCode == AI::MANUAL() ? 'manual'
		: 'off';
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
		mode   => $mode,
		modeCode => 0 + $modeCode,
		queue  => [ map { '' . $_ } @ai_seq[ 0 .. ( $#ai_seq < 7 ? $#ai_seq : 7 ) ] ],
	};
}

sub actorHash {
	my ( $actor, $kind ) = @_;
	return {} unless $actor;
	# Ground items never interpolate like moving actors. Reading calcPosition()
	# here could temporarily report another cell and detach the rendered icon
	# from the item OpenKore will actually pick up.
	my $p = $kind eq 'item' ? ( $actor->{pos} || $actor->{pos_to} || {} ) : calcPosition($actor);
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
		# Numeric job ID remains authoritative for rendering; this label is for
		# diagnostics/UI and must not duplicate the character name.
		$h{job}   = defined $jobs_lut{$job} ? $jobs_lut{$job} : "$job";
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
