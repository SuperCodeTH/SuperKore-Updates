#############################################################################
# wsbridge - route OpenKore server connections through SuperKore connector
#            (local TCP → gateway WSS → RoPlay).
#
# Connector is owned by SuperKore-Connector.exe (manager).
# If the local TCP listen port is down → show dialog and quit the bot.
# Closing a bot does NOT stop the shared connector (multi-bot safe).
#
# SK_TOKEN: prefer config wsBridge_token (prompted in Wx on start if missing),
# then connector.env / ~/.superkore/connector.env
#############################################################################
package OpenKore::Plugins::wsbridge;

use strict;
use FindBin qw($RealBin);
use File::Basename qw(dirname);
use File::Spec;
use IO::Socket::INET;
use Globals qw( %config $net $incomingMessages $interface $quit );
use Log qw( message warning error );
use Plugins;
use Network;

Plugins::register( 'wsbridge', 'route RO connection through SuperKore connector', \&onUnload );

my $hooks = Plugins::addHooks(
	[ 'start'              => \&onStart ],
	[ 'Network::connectTo' => \&onConnectTo ],
);

my $tokenPromptDone = 0;
my $connectorGateDone = 0;

sub onUnload {
	Plugins::delHooks($hooks) if $hooks;
	undef $hooks;
}

##
# Require SuperKore-Connector.exe already listening. Never auto-start.
sub requireConnectorOrQuit {
	my ( $bhost, $bport, $why ) = @_;
	$bhost ||= $config{wsBridge_host} || '127.0.0.1';
	$bport ||= $config{wsBridge_port} || 9901;
	return 1 if probeTcp( $bhost, $bport );

	# Wx MessageBox needs a Perl Unicode string (UTF-8 flagged).
	# Keep ASCII/English first so the dialog stays readable even if encoding fails.
	my $msg_bytes =
		  "Connector is not running\n\n"
		. "Please open SuperKore-Connector.exe first\n"
		. "(click Start until status is green),\n"
		. "then open the bot again.\n\n"
		. "Port checked: $bhost:$bport\n\n"
		. "ยังไม่ได้เปิด Connector\n"
		. "กรุณาเปิด SuperKore-Connector.exe ก่อน\n"
		. "(กด Start จนสถานะเป็นสีเขียว)\n"
		. "แล้วค่อยเปิดบอทใหม่";
	my $msg = $msg_bytes;
	eval {
		require Encode;
		$msg = Encode::decode( 'UTF-8', $msg_bytes );
	};
	eval {
		$interface->errorDialog($msg) if $interface;
	};
	error "[wsbridge] connector down at $bhost:$bport — open SuperKore-Connector.exe first ($why)\n",
		"connection";
	$quit = 1;
	return 0;
}

sub onStart {
	return unless $config{wsBridge};
	ensureTokenAtStart();
	return if $connectorGateDone;
	$connectorGateDone = 1;
	requireConnectorOrQuit(
		$config{wsBridge_host} || '127.0.0.1',
		$config{wsBridge_port} || 9901,
		'start',
	);
}

sub onConnectTo {
	my ( undef, $args ) = @_;

	return unless $config{wsBridge};

	# Always require a usable key — even if an old connector is already on 9901.
	my $token = resolveToken();
	unless ( tokenUsable($token) ) {
		ensureTokenAtStart();
		$token = resolveToken();
	}
	unless ( tokenUsable($token) ) {
		error "[wsbridge] ยังไม่มี SK_TOKEN — ใส่ wsBridge_token ใน config หรือ connector.env\n"
			. "  (ห้ามต่อเซิร์ฟโดยไม่มีคีย์)\n", "connection";
		return;
	}

	my $host  = $args->{host};
	my $port  = $args->{port};
	my $bhost = $config{wsBridge_host} || '127.0.0.1';
	my $bport = $config{wsBridge_port} || 9901;

	message "[wsbridge] routing $host:$port through connector $bhost:$bport\n", "connection";

	unless ( requireConnectorOrQuit( $bhost, $bport, 'connect' ) ) {
		return;
	}

	my $sock = new IO::Socket::INET(
		PeerAddr => $bhost,
		PeerPort => $bport,
		Proto    => 'tcp',
		Timeout  => 5,
	);

	if ( !$sock || !$sock->connected ) {
		error "[wsbridge] cannot reach connector at $bhost:$bport\n", "connection";
		requireConnectorOrQuit( $bhost, $bport, 'connect-fail' );
		return;
	}

	$sock->autoflush(1);
	my $proxy = $config{wsBridge_proxy};
	$sock->send( $proxy ? "$host:$port $proxy\n" : "$host:$port\n" );

	${ $args->{socket} } = $sock;
	${ $args->{return} } = 1;

	if ( $net && $net->getState() != Network::NOT_CONNECTED ) {
		$incomingMessages->nextMessageMightBeAccountID() if $incomingMessages;
	}

	message "[wsbridge] connected via SuperKore tunnel\n", "connection";
}

sub probeTcp {
	my ( $host, $port ) = @_;
	my $s = new IO::Socket::INET(
		PeerAddr => $host,
		PeerPort => $port,
		Proto    => 'tcp',
		Timeout  => 1,
	);
	return 0 unless $s && $s->connected;
	close $s;
	return 1;
}

sub looksLikeOpenkoreDir {
	my ($dir) = @_;
	return 0 unless $dir && -d $dir;
	return 1 if -f File::Spec->catfile( $dir, 'openkore.pl' );
	return 1 if -f File::Spec->catfile( $dir, 'start.exe' );
	return 1 if -f File::Spec->catfile( $dir, 'wxstart.exe' );
	return 0;
}

##
# Real install folder of OpenKore (NOT PerlApp temp). Prefer INTERPRETER=wxstart/start path.
sub openkoreDir {
	require Cwd;

	# 1) PerlApp / wxstart.exe sets INTERPRETER to full path of the exe
	if ( $ENV{INTERPRETER} && -f $ENV{INTERPRETER} ) {
		my $dir = File::Spec->rel2abs( dirname( $ENV{INTERPRETER} ) );
		return $dir if looksLikeOpenkoreDir($dir);
	}

	# 2) Current working directory (bats cd into openkore/)
	my $cwd = eval { Cwd::getcwd() } || '';
	return File::Spec->rel2abs($cwd) if looksLikeOpenkoreDir($cwd);

	# 3) FindBin — works for perl openkore.pl; may be wrong under PerlApp
	my $rb = $RealBin || '';
	$rb =~ s/[\/\\]+$//;
	return File::Spec->rel2abs($rb) if looksLikeOpenkoreDir($rb);

	# 4) Last resort: cwd anyway
	return File::Spec->rel2abs( $cwd || '.' );
}

##
# Consumer zip root = parent of openkore/ (has runtime/connector.cjs).
sub bundleRoot {
	my $okDir  = openkoreDir();
	my $parent = File::Spec->rel2abs( File::Spec->catdir( $okDir, '..' ) );
	my @roots  = ( $parent, $okDir );
	for my $root (@roots) {
		my $cjs = File::Spec->catfile( $root, 'runtime', 'connector.cjs' );
		return $root if -f $cjs;
	}
	# Also search upward a couple levels (odd extract layouts)
	my $walk = $okDir;
	for ( 1 .. 3 ) {
		$walk = File::Spec->rel2abs( File::Spec->catdir( $walk, '..' ) );
		my $cjs = File::Spec->catfile( $walk, 'runtime', 'connector.cjs' );
		return $walk if -f $cjs;
	}
	return $parent;
}

sub findNode {
	my ($root) = @_;
	my @candidates = (
		File::Spec->catfile( $root, 'runtime', 'node', 'node.exe' ),
		File::Spec->catfile( $root, 'runtime', 'node', 'node' ),
		File::Spec->catfile( $root, 'runtime', 'node.exe' ),
	);
	for my $c (@candidates) {
		return File::Spec->rel2abs($c) if -f $c;
	}
	if ( my $path = $ENV{PATH} ) {
		my $sep     = $^O eq 'MSWin32' ? ';' : ':';
		my $exeName = $^O eq 'MSWin32' ? 'node.exe' : 'node';
		for my $dir ( split /$sep/, $path ) {
			next unless length $dir;
			my $exe = File::Spec->catfile( $dir, $exeName );
			return File::Spec->rel2abs($exe) if -f $exe;
		}
	}
	return undef;
}

sub readEnvFile {
	my ($file) = @_;
	my %env;
	return \%env unless $file && -f $file;
	open my $fh, '<:encoding(UTF-8)', $file or return \%env;
	while ( my $line = <$fh> ) {
		$line =~ s/\r?\n\z//;
		next if $line =~ /^\s*#/ || $line !~ /\S/;
		if ( $line =~ /^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)\s*$/ ) {
			my ( $k, $v ) = ( $1, $2 );
			$v =~ s/^["']|["']$//g;
			$env{$k} = $v;
		}
	}
	close $fh;
	return \%env;
}

sub tokenUsable {
	my ($t) = @_;
	$t = defined $t ? $t : '';
	$t =~ s/^\s+|\s+$//g;
	return 0 unless $t =~ /^sk_\S+$/i && length($t) >= 8;
	return 0 if $t =~ /ใส่คีย์|changeme|sk_here|sk_example|your\.key/i;
	return 1;
}

sub stockControlConfigPath {
	return File::Spec->catfile( openkoreDir(), 'control', 'config.txt' );
}

sub currentControlConfigPath {
	my $path;
	eval {
		require Settings;
		$path = Settings::getControlFilename('config.txt');
	};
	return $path if $path && length $path;
	return stockControlConfigPath();
}

sub readConfigKey {
	my ( $file, $key ) = @_;
	return '' unless $file && -f $file && $key;
	open my $fh, '<:encoding(UTF-8)', $file or return '';
	while ( my $line = <$fh> ) {
		$line =~ s/\r?\n\z//;
		next if $line =~ /^\s*#/;
		if ( $line =~ /^\s*\Q$key\E\s+(.*)$/ ) {
			my $v = $1;
			$v =~ s/\s+#.*$//;
			$v =~ s/^\s+|\s+$//g;
			close $fh;
			return $v;
		}
	}
	close $fh;
	return '';
}

sub upsertConfigKey {
	my ( $file, $key, $value ) = @_;
	return 0 unless $file && $key;
	my $dir = dirname($file);
	mkdir $dir unless -d $dir;
	my $text = '';
	if ( -f $file ) {
		open my $in, '<:encoding(UTF-8)', $file or return 0;
		local $/;
		$text = <$in> // '';
		close $in;
	}
	my $line = "$key $value";
	if ( $text =~ /^\s*\Q$key\E\s+/m ) {
		$text =~ s/^\s*\Q$key\E\s+.*$/$line/m;
	}
	else {
		$text =~ s/\s+\z//;
		$text .= "\n" if length $text;
		$text .= "$line\n";
	}
	open my $out, '>:encoding(UTF-8)', $file or return 0;
	print {$out} $text;
	close $out;
	return 1;
}

sub syncConnectorEnvToken {
	my ($token) = @_;
	my $root    = bundleRoot();
	my $envPath = File::Spec->catfile( $root, 'connector.env' );
	my $text    = '';
	if ( -f $envPath ) {
		open my $in, '<:encoding(UTF-8)', $envPath or return 0;
		local $/;
		$text = <$in> // '';
		close $in;
	}
	else {
		my $example = File::Spec->catfile( $root, 'connector.env.example' );
		if ( -f $example ) {
			open my $ex, '<:encoding(UTF-8)', $example;
			local $/;
			$text = <$ex> // '';
			close $ex;
		}
	}
	if ( $text =~ /^SK_TOKEN=/m ) {
		$text =~ s/^SK_TOKEN=.*$/SK_TOKEN=$token/m;
	}
	else {
		$text =~ s/\s+\z//;
		$text .= "\n" if length $text;
		$text .= "SK_TOKEN=$token\n";
	}
	open my $out, '>:encoding(UTF-8)', $envPath or return 0;
	print {$out} $text;
	close $out;
	return 1;
}

sub loadEnvMerged {
	my $root    = bundleRoot();
	my $envPath = File::Spec->catfile( $root, 'connector.env' );
	my $homeEnv = File::Spec->catfile( $ENV{USERPROFILE} || $ENV{HOME} || '', '.superkore', 'connector.env' );
	my $env     = readEnvFile($envPath);
	my $env2    = readEnvFile($homeEnv);
	for my $k ( keys %$env2 ) {
		$env->{$k} = $env2->{$k} if length( $env2->{$k} // '' );
	}
	return ( $env, $envPath );
}

##
# Resolve token: live config → stock control → env files.
sub resolveToken {
	my $t = $config{wsBridge_token} // '';
	return $t if tokenUsable($t);

	$t = readConfigKey( stockControlConfigPath(), 'wsBridge_token' );
	if ( tokenUsable($t) ) {
		$config{wsBridge_token} = $t;
		return $t;
	}

	$t = readConfigKey( currentControlConfigPath(), 'wsBridge_token' );
	if ( tokenUsable($t) ) {
		$config{wsBridge_token} = $t;
		return $t;
	}

	my ( $env ) = loadEnvMerged();
	$t = $env->{SK_TOKEN} // '';
	if ( tokenUsable($t) ) {
		$config{wsBridge_token} = $t;
		return $t;
	}
	return '';
}

sub persistToken {
	my ($token) = @_;
	return 0 unless tokenUsable($token);
	$config{wsBridge_token} = $token;

	my $stock = stockControlConfigPath();
	upsertConfigKey( $stock, 'wsBridge_token', $token );

	my $cur = currentControlConfigPath();
	if ( $cur && File::Spec->rel2abs($cur) ne File::Spec->rel2abs($stock) ) {
		upsertConfigKey( $cur, 'wsBridge_token', $token );
	}

	syncConnectorEnvToken($token);
	message "[wsbridge] saved wsBridge_token to control\\config.txt (+ connector.env)\n", "connection";
	return 1;
}

sub promptAndSaveToken {
	unless ( $interface && $interface->can('query') ) {
		warning "[wsbridge] no SK_TOKEN yet — set wsBridge_token in control\\config.txt\n", "connection";
		return '';
	}

	my $answer = $interface->query(
		"ใส่คีย์ SuperKore (SK_TOKEN) จากร้าน\n"
			. "ตัวอย่าง: sk_....\n"
			. "จะบันทึกใน control\\config.txt และ connector.env",
		title      => 'SuperKore SK_TOKEN',
		cancelable => 1,
		isPassword => 1,
	);

	if ( !defined $answer || $answer eq '' ) {
		warning "[wsbridge] ข้ามการใส่คีย์ — ต่อเซิร์ฟไม่ได้จนกว่าจะมี wsBridge_token\n", "connection";
		return '';
	}

	$answer =~ s/^\s+|\s+$//g;
	unless ( tokenUsable($answer) ) {
		error "[wsbridge] คีย์ไม่ถูกต้อง (ต้องขึ้นต้นด้วย sk_)\n", "connection";
		return '';
	}

	persistToken($answer);
	return $answer;
}

sub ensureTokenAtStart {
	return if $tokenPromptDone;
	$tokenPromptDone = 1;
	return if tokenUsable( resolveToken() );
	promptAndSaveToken();
}

1;
