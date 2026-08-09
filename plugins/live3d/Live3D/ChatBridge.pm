#############################################################################
# Live3D::ChatBridge - hot-patch chat into running live3d /cmd (no full reload).
#############################################################################
package Live3D::ChatBridge;

use strict;
use warnings;
use Commands;
use Log qw( message warning );
use Translation qw( TF );
use Globals qw( $char $net $field );
use Network;
use Utils qw( timeOut );
use File::Spec;

my $patched;
my $hooks;
my $inboxTimeout = { time => 0, timeout => 0.25 };
my $INBOX;

sub install {
	return if $patched;
	$patched = 1;

	eval {
		require File::Basename;
		my $here = ( caller(0) )[1];
		my $dir  = File::Basename::dirname($here);           # .../Live3D
		my $root = File::Basename::dirname($dir);            # .../live3d
		$INBOX = File::Spec->catfile( $root, 'inbox.jsonl' );
		1;
	};

	patchHandleCmd();
	$hooks = Plugins::addHooks( [ 'mainLoop_pre' => \&onMainLoop ] ) if !$hooks;
	message "[live3d] chat bridge ready (c/p/g)\n", 'success';
}

sub onUnload {
	Plugins::delHooks($hooks) if $hooks;
	undef $hooks;
	$patched = 0;
}

sub patchHandleCmd {
	return unless defined &OpenKore::Plugins::live3d::handleCmdRequest;
	my $orig = \&OpenKore::Plugins::live3d::handleCmdRequest;

	no warnings 'redefine';
	*OpenKore::Plugins::live3d::handleCmdRequest = sub {
		my ( $method, $body, $req ) = @_;
		my %p = %{ parseBody( $method, $body ) || {} };
		my $op = lc( $p{op} || $p{cmd} || $p{action} || '' );
		$op =~ s/^\s+|\s+$//g;

		if ( $op eq 'chat' || $op eq 'c' || $op eq 'p' || $op eq 'g' || $op eq 'bg' ) {
			return runChat( $op, \%p );
		}
		return $orig->( $method, $body, $req );
	};
}

sub runChat {
	my ( $op, $p ) = @_;
	unless ( $net && $net->getState() == Network::IN_GAME && $char ) {
		return { ok => \0, error => 'not_in_game' };
	}
	my $text = $p->{text} // $p->{msg} // $p->{message} // '';
	$text =~ s/^\s+|\s+$//g;
	return { ok => \0, error => 'empty_chat' } unless length($text);

	eval {
		require Encode;
		$text = Encode::decode( 'UTF-8', $text ) unless Encode::is_utf8($text);
		1;
	};
	$text =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f]//g;
	$text = substr( $text, 0, 180 ) if length($text) > 180;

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

sub onMainLoop {
	return unless $INBOX && -f $INBOX;
	return unless timeOut($inboxTimeout);
	$inboxTimeout->{time} = time;

	my @lines;
	eval {
		open my $fh, '<:raw', $INBOX or return;
		local $/;
		my $all = <$fh>;
		close $fh;
		unlink $INBOX;
		@lines = split /\r?\n/, ( $all || '' );
		1;
	};
	for my $line (@lines) {
		next unless $line =~ /\S/;
		my $p = parseJsonLine($line);
		next unless $p;
		my $op = lc( $p->{op} || 'c' );
		runChat( $op, $p );
	}
}

sub parseBody {
	my ( $method, $body ) = @_;
	$body = '' unless defined $body;
	if ( $method eq 'GET' && $body ) {
		my %p;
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
		return \%p;
	}
	return parseJsonLine($body);
}

sub parseJsonLine {
	my ($s) = @_;
	return {} unless defined $s && $s =~ /\S/;
	$s =~ s/^\s+|\s+$//g;
	return {} unless $s =~ /^\{/;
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

1;

