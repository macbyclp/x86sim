# x86Sim on Windows: sets x86Sim up in a WSL 2 distribution of its own and opens the hub in an app window.
#
#   irm https://raw.githubusercontent.com/x86sim/x86sim/main/build/release/windows.ps1 | iex
#
# The first run installs: WSL when it is missing (one administrator prompt, then a restart of Windows), Ubuntu as the
# distribution "x86Sim", the host programs x86Sim uses, the latest AppImage (checked against the release's SHA256SUMS)
# and a Start menu entry, which runs `windows.ps1 open`. A run after that repairs what is missing and opens the hub.
#   windows.ps1 [install | open | stop | uninstall]
# Other distributions and .wslconfig are left alone. Runs in Windows PowerShell 5.1, which every Windows has.
param([ValidateSet('install', 'open', 'stop', 'uninstall')][string]$Command = 'install')

# wrapped, so that a download cut short by the network runs nothing, and `iex` leaves no functions or settings behind
& {
    param($Command, $Self)
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $Distro = 'x86Sim'
    $Image = 'Ubuntu-24.04'
    $User = 'x86sim'
    $Source = 'https://raw.githubusercontent.com/x86sim/x86sim/main/build/release/windows.ps1'
    $Dir = Join-Path $env:LOCALAPPDATA 'x86Sim'
    $Shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'x86Sim.lnk'
    $PowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    # wsl.exe writes UTF-16 otherwise
    $env:WSL_UTF8 = '1'

    function Say($text) { Write-Host "x86Sim: $text" }

    # wsl.exe in front of the user; throws when it fails
    function Invoke-Wsl([string[]]$Arguments, [string]$What) {
        & wsl.exe @Arguments | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "$What failed (wsl.exe exit code $LASTEXITCODE)" }
    }

    # The arguments that run a shell script in the distribution. As base64: PowerShell 5.1 drops the quotes in a native
    # command's arguments, and puts a byte order mark and CRLF into what it pipes to one
    function Get-LinuxCommand([string]$Script, [string]$As) {
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Script.Replace("`r", '')))
        '-d', $Distro, '-u', $As, '--cd', '~', '--exec', 'bash', '-c', "bash <(echo $b64|base64 -d)"
    }

    function Test-Distro {
        $names = & wsl.exe --list --quiet 2>$null
        [bool]($names | Where-Object { $_.Trim() -eq $Distro })
    }

    function Install-Wsl {
        & wsl.exe --version > $null 2>&1
        $present = $LASTEXITCODE -eq 0
        # the virtual machine service is there once the Virtual Machine Platform is on and Windows has restarted
        if ($present -and (Get-Service vmcompute -ErrorAction SilentlyContinue)) { return $true }
        $feature = Get-CimInstance Win32_OptionalFeature -Filter "Name='VirtualMachinePlatform'"
        if (-not $present -or $feature.InstallState -ne 1) {
            Say 'installing WSL 2; Windows asks for an administrator'
            $p = Start-Process wsl.exe -ArgumentList '--install', '--no-distribution' -Verb RunAs -Wait -PassThru
            if ($p.ExitCode -ne 0) { throw "installing WSL failed (exit code $($p.ExitCode)); see https://aka.ms/wslinstall" }
        }
        if (Get-Service vmcompute -ErrorAction SilentlyContinue) { return $true }
        # a plain restart leaves the feature pending while a Windows update waits for its own
        Say 'WSL is installed. Restart Windows (with "Update and restart" where the Start menu offers it), then run the'
        Say 'same command again.'
        return $false
    }

    function Install-Distro {
        if (-not (Test-Distro)) {
            Say "downloading $Image as the WSL distribution $Distro"
            Invoke-Wsl @('--install', $Image, '--name', $Distro, '--no-launch') "installing $Image (WSL 2.4.4 or newer is needed: wsl --update)"
        }
        Say 'setting up the distribution'
        $root = @'
set -eu
export DEBIAN_FRONTEND=noninteractive
id -u @USER@ > /dev/null 2>&1 || useradd -m -s /bin/bash @USER@
cat > /etc/wsl.conf <<'EOF'
[boot]
systemd=true
[user]
default=@USER@
EOF
# a device takes about 70 inotify instances (core setup.rs inotify_check)
echo fs.inotify.max_user_instances=1024 > /etc/sysctl.d/80-x86sim.conf
# also for the hub's installs: ffmpeg's and tesseract's recommendations bring a desktop's worth of packages
echo 'APT::Install-Recommends "false";' > /etc/apt/apt.conf.d/80x86sim
# fuse3: mounts the AppImage; pkexec: the hub's installs; libx11 to libxext6: Darling's iokitd
apt-get update -q
apt-get install -y -q ca-certificates curl fuse3 pkexec libvulkan1 libx11-6 libxrandr2 libxext6
'@
        Invoke-Wsl (Get-LinuxCommand $root.Replace('@USER@', $User) 'root') 'setting up the distribution'
        # wsl.conf is read when the distribution starts. Not when it already applies: the restart would end the devices
        # that run
        if ((& wsl.exe -d $Distro --exec id -un) -ne $User) { Invoke-Wsl @('--terminate', $Distro) 'restarting the distribution' }
    }

    function Install-X86Sim {
        $app = @'
set -eu
export PATH="$HOME/.local/bin:$PATH"
[ ! -x "$HOME/.local/bin/x86sim" ] || exit 0
mkdir -p ~/Applications ~/.local/bin
cd ~/Applications
# the tag the latest release redirects to: no API call, so no rate limit
rel=https://github.com/x86sim/x86sim/releases
tag=$(curl -fsSLI -o /dev/null -w '%{url_effective}' $rel/latest)
tag=${tag##*/}
f=x86sim-${tag#v}-x86_64.AppImage
echo "x86Sim: downloading $f"
curl -fL --retry 3 -C - --progress-bar -o "$f.part" "$rel/download/$tag/$f"
want=$(curl -fsSL --retry 3 "$rel/download/$tag/SHA256SUMS" | awk -v f="$f" '{ sub(/^\*/, "", $2) } $2 == f { print $1 }')
if [ -z "$want" ] || ! echo "$want  $f.part" | sha256sum -c --status; then
	rm -f "$f.part"
	echo "x86Sim: $f does not match the release's SHA256SUMS; run this again" >&2
	exit 1
fi
chmod +x "$f.part"
mv "$f.part" "$f"
"./$f" version
ln -sfn ../share/x86sim/x86sim.AppImage ~/.local/bin/x86sim
'@
        Invoke-Wsl (Get-LinuxCommand $app $User) 'installing x86Sim'
        # the host programs, by x86Sim's own list (core hosttools.rs), which prints a pkexec command
        $plan = & wsl.exe @(Get-LinuxCommand '~/.local/bin/x86sim aot setup install-missing --dry-run' $User)
        if ($LASTEXITCODE -ne 0) { throw 'x86sim aot setup install-missing --dry-run failed' }
        $line = $plan | Where-Object { $_ -match '^pkexec apt-get install -y [a-z0-9 .+-]+$' } | Select-Object -First 1
        if ($line) {
            Say 'installing the programs x86Sim uses'
            Invoke-Wsl (Get-LinuxCommand ('DEBIAN_FRONTEND=noninteractive ' + $line.Substring(7)) 'root') 'installing the programs x86Sim uses'
        }
    }

    function Install-Shortcut {
        New-Item -ItemType Directory -Force $Dir | Out-Null
        $script = Join-Path $Dir 'windows.ps1'
        if (-not $Self) { Invoke-WebRequest $Source -UseBasicParsing -OutFile $script }
        elseif ($Self -ne $script) { Copy-Item $Self $script -Force }
        $s = (New-Object -ComObject WScript.Shell).CreateShortcut($Shortcut)
        $s.TargetPath = $PowerShell
        $s.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$script`" open"
        $s.WorkingDirectory = $Dir
        # minimized
        $s.WindowStyle = 7
        $s.Description = "Apple's simulators and systems on this PC"
        $s.Save()
    }

    # Brings the app window a browser was started for with `$Argument` to the front; false when there is none
    function Show-Window([string]$Argument) {
        $window = Get-CimInstance Win32_Process -Filter "Name='msedge.exe' OR Name='chrome.exe'" |
            Where-Object { $_.CommandLine -and $_.CommandLine.Contains($Argument) -and -not $_.CommandLine.Contains('--type=') } |
            ForEach-Object { (Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue).MainWindowHandle } |
            Where-Object { $_ -and $_ -ne [IntPtr]::Zero } | Select-Object -First 1
        if (-not $window) { return $false }
        $user32 = Add-Type -Namespace X86Sim -Name User32 -PassThru -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr w);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr w, int how);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr w);
'@
        # 9: SW_RESTORE
        if ($user32::IsIconic($window)) { [void]$user32::ShowWindow($window, 9) }
        [void]$user32::SetForegroundWindow($window)
        return $true
    }

    function Open-Hub {
        if (-not (Test-Distro)) { throw 'x86Sim is not installed; run windows.ps1 install' }
        $out = & wsl.exe @(Get-LinuxCommand '~/.local/bin/x86sim serve --bg' $User)
        if ($LASTEXITCODE -ne 0) { throw 'x86sim serve --bg failed' }
        # the first "local" address is the control link. Its token is needed: a Windows browser reaches the hub through
        # WSL's relay, where the hub cannot see whose connection it is (core share/server.rs local_owner)
        $url = $out | Where-Object { $_ -match '^\s+local\s+(http://127\.0\.0\.1:\S+)' } | ForEach-Object { $Matches[1] } | Select-Object -First 1
        if (-not $url) { throw 'x86sim serve --bg printed no local address' }
        # WSL stops a distribution no Windows program uses, with the devices in it: a hidden wsl.exe stays while the hub
        # or a device runs (each is a systemd user unit x86sim-*); the lock keeps it to one
        $keep = @'
export XDG_RUNTIME_DIR=/run/user/$(id -u)
exec 9> "$XDG_RUNTIME_DIR/x86sim-windows.lock"
flock -n 9 || exit 0
while systemctl --user --quiet is-active 'x86sim-*'; do sleep 10 9>&-; done
'@
        $quoted = Get-LinuxCommand $keep $User | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } }
        Start-Process wsl.exe -ArgumentList $quoted -WindowStyle Hidden
        $browser = 'msedge.exe', 'chrome.exe' | ForEach-Object {
            (Get-ItemProperty "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$_", "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$_" -ErrorAction SilentlyContinue).'(default)'
        } | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
        # as core share/app.rs: an app window with a profile of its own, so the keys reach the device
        if ($browser) {
            if (Show-Window "--app=$url") { return }
            Start-Process $browser "--app=$url", "`"--user-data-dir=$(Join-Path $Dir 'app-window')`"", '--no-first-run', '--no-default-browser-check', '--window-size=1360,880'
        } else { Start-Process $url }
        Say 'the hub is open'
    }

    function Uninstall-X86Sim {
        Say "this deletes the WSL distribution $Distro with its devices, their data and the systems downloaded into it."
        if ((Read-Host 'Type yes to go on') -ne 'yes') { return }
        if (Test-Distro) { Invoke-Wsl @('--unregister', $Distro) 'removing the distribution' }
        Remove-Item $Shortcut -ErrorAction SilentlyContinue
        Remove-Item $Dir -Recurse -Force -ErrorAction SilentlyContinue
        Say 'removed. WSL itself stays.'
    }

    switch ($Command) {
        'install' {
            if (-not [Environment]::Is64BitOperatingSystem -or $env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { throw 'x86Sim needs an x86-64 processor' }
            if ([Environment]::OSVersion.Version.Build -lt 19041) { throw 'WSL 2 needs Windows 10 2004 or newer' }
            Say "Apple's license allows its simulators and systems only on Apple-branded computers. Before you go on, read"
            Say "https://github.com/x86sim/x86sim#apples-software-and-terms"
            if (-not (Install-Wsl)) { return }
            Install-Distro
            Install-X86Sim
            Install-Shortcut
            Open-Hub
        }
        'open' { Open-Hub }
        'stop' {
            # the distribution's end stops the hub and every device
            if (Test-Distro) { Invoke-Wsl @('--terminate', $Distro) 'stopping the distribution' }
        }
        'uninstall' { Uninstall-X86Sim }
    }
} $Command $PSCommandPath
