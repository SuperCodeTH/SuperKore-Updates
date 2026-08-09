#############################################################################
# Live3D::WxViewer - floating Electron 3D window (no cmd/powershell popups).
#############################################################################
package Live3D::WxViewer;

use strict;
use warnings;
use Log qw( message warning error );
use Globals qw( %config );
use File::Spec;
use File::Basename qw( dirname );

my $embedPid;
my $hooked;
my $ifaceRef;
my $launchLockUntil = 0;

use constant CREATE_NO_WINDOW       => 0x08000000;
use constant DETACHED_PROCESS       => 0x00000008;
use constant CREATE_NEW_PROCESS_GROUP => 0x00000200;

sub openViewer {
	my ($iface) = @_;
	$ifaceRef = $iface;
	hookMapDock($iface) if $iface;

	# Patch chat into the already-running live3d /cmd handler (fixes unknown_op).
	eval {
		require Live3D::ChatBridge;
		Live3D::ChatBridge::install();
		1;
	} or do {
		warning "[live3d] ChatBridge failed: $@\n";
	};

	if ( $iface && $iface->{mapDock} ) {
		eval { $iface->{mapDock}->attach; };
		message "[live3d] Map dock open โ€” starting 3D windowโ€ฆ\n", 'success';
	}

	return launchWindow();
}

sub hookMapDock {
	my ($iface) = @_;
	return if $hooked;
	my $dock = $iface->{mapDock};
	return unless $dock;

	my $prevShowSelf = $dock->{showFuncSelf};
	my $prevShow     = $dock->{showFunc};
	my $prevShowData = $dock->{showFuncData};
	my $prevHideSelf = $dock->{hideFuncSelf};
	my $prevHide     = $dock->{hideFunc};
	my $prevHideData = $dock->{hideFuncData};

	$dock->setShowFunc(
		$iface,
		sub {
			my ( $self, $dockObj, $data ) = @_;
			$prevShow->( $prevShowSelf, $dockObj, $prevShowData ) if $prevShow;
			# Do not auto-launch 3D on every Map show โ€” only via Map 3D / live3d open.
		}
	);

	$dock->setHideFunc(
		$iface,
		sub {
			my ( $self, $dockObj, $data ) = @_;
			$prevHide->( $prevHideSelf, $dockObj, $prevHideData ) if $prevHide;
		}
	);

	$hooked = 1;

	# Installing here covers the View-menu hook path (loadWxViewer without openViewer).
	eval {
		require Live3D::ChatBridge;
		Live3D::ChatBridge::install();
		1;
	};
}

sub closeViewer {
	killEmbed();
}

sub isOpen {
	return $embedPid && processAlive($embedPid) ? 1 : 0;
}

sub processAlive {
	my ($pid) = @_;
	return 0 unless $pid && $^O =~ /MSWin32/i;
	# Avoid `tasklist` (flashes a console). Use Win32::Process Open.
	my $alive = 0;
	eval {
		require Win32::Process;
		my $proc;
		if (
			Win32::Process::Open( $proc, $pid, 0 )
			|| Win32::Process::Open( $proc, $pid, 1 )
		) {
			my $exit = 0;
			$proc->GetExitCode($exit);
			# STILL_ACTIVE = 259
			$alive = 1 if defined $exit && $exit == 259;
		}
		1;
	};
	return $alive if $alive;

	# Fallback without console flash: Win32::API OpenProcess
	eval {
		require Win32::API;
		my $OpenProcess = Win32::API->new( 'kernel32', 'OpenProcess', 'NIN', 'N' );
		my $CloseHandle = Win32::API->new( 'kernel32', 'CloseHandle', 'N', 'N' );
		my $GetExitCodeProcess = Win32::API->new( 'kernel32', 'GetExitCodeProcess', 'NP', 'I' );
		return 0 unless $OpenProcess && $GetExitCodeProcess;
		my $h = $OpenProcess->Call( 0x1000, 0, $pid );    # PROCESS_QUERY_LIMITED_INFORMATION rough
		$h = $OpenProcess->Call( 0x0400, 0, $pid ) unless $h;  # PROCESS_QUERY_INFORMATION
		return 0 unless $h;
		my $code = pack( 'L', 0 );
		my $ok = $GetExitCodeProcess->Call( $h, $code );
		$CloseHandle->Call($h) if $CloseHandle;
		return 0 unless $ok;
		my $exit = unpack( 'L', $code );
		$alive = 1 if $exit == 259;
		1;
	};
	return $alive ? 1 : 0;
}

sub viewerUrl {
	my $port = int( $config{live3d_vite_port} || 5820 );
	return "http://127.0.0.1:$port/applications/browser-examples/live3d.html";
}

sub gameviewDir {
	return $config{live3d_gameview}
		|| File::Spec->rel2abs(
			File::Spec->catdir( dirname(__FILE__), '..', '..', '..', 'gameview' )
		);
}

sub robrowserDir {
	return File::Spec->catdir( gameviewDir(), 'robrowser' );
}

sub electronExe {
	my $exe = File::Spec->catfile( robrowserDir(), 'node_modules', 'electron', 'dist', 'electron.exe' );
	return $exe if -f $exe;
	return undef;
}

sub windowScript {
	return File::Spec->catfile( robrowserDir(), 'applications', 'electron', 'live3d-window-main.js' );
}

sub preferredSize {
	my $w = int( $config{live3d_win_w} || 1280 );
	my $h = int( $config{live3d_win_h} || 800 );
	$w = 1280 if $w < 400;
	$h = 800  if $h < 300;
	return ( $w, $h );
}

sub spawnHidden {
	my ( $app, $cmdLine, $cwd ) = @_;
	$cwd ||= '.';
	my $pid;
	eval {
		require Win32::Process;
		my $flags = CREATE_NO_WINDOW | DETACHED_PROCESS;
		my $proc;
		my $ok = Win32::Process::Create(
			$proc,
			$app,
			$cmdLine,
			0,
			$flags,
			$cwd
		);
		if ( $ok && $proc ) {
			$pid = $proc->GetProcessID();
		}
		1;
	};
	unless ($pid) {
		eval {
			require Win32;
			Win32::Spawn( $app, $cmdLine, $pid );
			1;
		};
	}
	return $pid;
}

sub terminatePidSilent {
	my ($pid) = @_;
	return unless $pid;
	eval {
		require Win32::Process;
		my $proc;
		if ( Win32::Process::Open( $proc, $pid, 1 ) ) {
			$proc->Kill(0);
		}
		1;
	};
}

sub launchWindow {
	# Debounce rapid double-open (menu + shortcut / map dock).
	my $now = time;
	if ( $now < $launchLockUntil ) {
		return isOpen() ? 1 : 0;
	}
	if ( $embedPid && processAlive($embedPid) ) {
		message "[live3d] 3D window already running (pid=$embedPid)\n", 'list';
		return 1;
	}

	my $exe = electronExe();
	my $js  = windowScript();
	unless ( $exe && -f $exe ) {
		error "[live3d] electron.exe not found\n";
		return 0;
	}
	unless ( -f $js ) {
		error "[live3d] missing live3d-window-main.js\n";
		return 0;
	}

	eval {
		OpenKore::Plugins::live3d::ensureViewerDeps();
		1;
	};

	# Do NOT mass-kill electron via powershell/taskkill (causes cmd flashes + open/close loops).
	# Only stop our previous tracked pid if it is somehow zombie-tracked.
	if ( $embedPid && !processAlive($embedPid) ) {
		undef $embedPid;
	}

	my ( $w, $h ) = preferredSize();
	my $url = viewerUrl();
	my $cmdLine = '"' . $exe . '" "' . $js . '" --width=' . $w . ' --height=' . $h . ' --url="' . $url . '"';
	my $cwd = robrowserDir();

	my $pid = spawnHidden( $exe, $cmdLine, $cwd );
	$launchLockUntil = $now + 3;

	unless ($pid) {
		error "[live3d] failed to spawn Electron (no console fallback โ€” avoid cmd popups)\n";
		return 0;
	}

	$embedPid = $pid;
	message "[live3d] 3D window started pid=$pid (${w}x${h})\n", 'success';
	return 1;
}

sub killEmbed {
	if ($embedPid) {
		terminatePidSilent($embedPid);
	}
	undef $embedPid;
}

# When this file is (re)loaded via do(), patch chat immediately.
eval {
	require Live3D::ChatBridge;
	Live3D::ChatBridge::install();
	1;
};

1;

