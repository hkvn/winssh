# winssh: temporary SSH access to this Windows PC through a Cloudflare quick tunnel.
#   powershell -c "irm https://raw.githubusercontent.com/hkvn/winssh/main/setup.ps1 | iex"
# Everything lives in "C:\Program Files\winssh". An existing OpenSSH install is not touched.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'  # the progress bar makes downloads very slow in PowerShell 5.1
    $base = 'https://raw.githubusercontent.com/hkvn/winssh/main'
    $opensshVersion = '10.4.0.0p1-Preview'
    $dir = "$env:ProgramFiles\winssh"
    $user = 'winssh-temp'

    if ($env:USERNAME -eq $user) { Write-Host 'Run setup on the PC itself, not inside a winssh session.'; return }

    $me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Host 'Click Yes on the Windows prompt. Setup continues in the new window.'
        Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile -NoExit -ExecutionPolicy Bypass -Command `"irm $base/setup.ps1 | iex`""
        return
    }

    function Get-FreePort {
        $listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $listener.LocalEndpoint.Port
        $listener.Stop()
    }

    $stop = Invoke-RestMethod "$base/stop.ps1"
    Invoke-Expression $stop  # start clean if a previous run exists

    try {
        # Real OS architecture: $env:PROCESSOR_ARCHITECTURE lies in emulated processes.
        $arch = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment').PROCESSOR_ARCHITECTURE
        $opensshName = 'OpenSSH-' + @{ AMD64 = 'Win64'; ARM64 = 'ARM64'; x86 = 'Win32' }[$arch]
        $cloudflaredArch = if ($arch -eq 'AMD64') { 'amd64' } else { '386' }  # no ARM64 build; 386 runs on every ARM64 Windows
        $openssh = "$dir\$opensshName"

        Write-Host '[1/4] Downloading OpenSSH and cloudflared from GitHub...'
        New-Item -ItemType Directory $dir | Out-Null

        # Remove everything at the next power-on, from a local copy because the network may not be up yet.
        # Registered first, so an interrupted setup is cleaned up too. stop.ps1 also starts this task.
        try { Set-ExecutionPolicy Bypass -Scope Process -Force } catch { }  # the task cmdlets are script modules
        $stop | Set-Content -Encoding ascii "$dir\stop.ps1"
        # Reads the whole file before running it: a pipe would keep it open, and it could not be deleted.
        # Without stop.ps1, an earlier cleanup was cut off by a shutdown: only files and this task are left.
        $command = "if (Test-Path '$dir\stop.ps1') { iex (Get-Content -Raw '$dir\stop.ps1') } else { Remove-Item '$dir' -Recurse -Force; schtasks /delete /tn winssh-stop /f }"
        $action = New-ScheduledTaskAction -Execute powershell -Argument "-NoProfile -ExecutionPolicy Bypass -Command `"$command`""
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        # Power-on after "Shut down" is usually not a boot: Fast Startup resumes the running services and
        # skips startup triggers. Windows logs it as Kernel-Boot event 27 with boot type 1.
        $fastStartup = Get-CimClass MSFT_TaskEventTrigger -Namespace root/Microsoft/Windows/TaskScheduler | New-CimInstance -ClientOnly
        $fastStartup.Enabled = $true
        $fastStartup.Subscription = '<QueryList><Query Path="System"><Select>*[System[Provider[@Name="Microsoft-Windows-Kernel-Boot"] and EventID=27] and EventData[Data[@Name="BootType"]="1"]]</Select></Query></QueryList>'
        $triggers = (New-ScheduledTaskTrigger -AtStartup), $fastStartup
        Register-ScheduledTask winssh-stop -Action $action -Trigger $triggers -Settings $settings -User SYSTEM -RunLevel Highest -Force | Out-Null

        # Access lasts as long as this window. A closed or killed window cannot clean up after itself,
        # so a watcher outside it waits for this process to end and then starts the cleanup.
        $action = New-ScheduledTaskAction -Execute powershell -Argument "-NoProfile -ExecutionPolicy Bypass -Command `"Wait-Process -Id $PID -ErrorAction SilentlyContinue; schtasks /run /tn winssh-stop`""
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
        Register-ScheduledTask winssh-watch -Action $action -Settings $settings -User SYSTEM -RunLevel Highest -Force | Out-Null
        Start-ScheduledTask winssh-watch

        Invoke-WebRequest -UseBasicParsing "https://github.com/PowerShell/Win32-OpenSSH/releases/download/$opensshVersion/$opensshName.zip" -OutFile "$dir\openssh.zip"
        Invoke-WebRequest -UseBasicParsing "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-$cloudflaredArch.exe" -OutFile "$dir\cloudflared.exe"
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory("$dir\openssh.zip", $dir)

        Write-Host '[2/4] Creating a temporary admin account...'
        $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789'
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        $bytes = New-Object byte[] 12
        do {
            $rng.GetBytes($bytes)
            # 14 characters: "net user" asks for confirmation above that.
            $password = (-join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })) -replace '(.{4})(?=.)', '$1-'
        } until ($password -cmatch '[A-Z]' -and $password -cmatch '[a-z]' -and $password -match '\d')
        net user $user $password /add | Out-Null
        if ($LASTEXITCODE) { throw "could not create the account $user" }
        # Group names are localized, so look up Administrators by SID.
        $admins = (New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544').Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]
        net localgroup $admins $user /add | Out-Null
        if ($LASTEXITCODE) { throw "could not add $user to $admins" }

        Write-Host '[3/4] Starting the SSH server...'
        # sshd creates %ProgramData%\ssh on its own; remember whether it is ours to delete.
        if (-not (Test-Path "$env:ProgramData\ssh")) { New-Item "$dir\created-programdata-ssh" | Out-Null }
        Start-Process "$openssh\ssh-keygen.exe" "-q -t ed25519 -N `"`" -f `"$dir\host_key`"" -Wait -NoNewWindow
        # sshd rejects a host key owned by, or open to, the user who ran setup: only SYSTEM and Administrators.
        $acl = New-Object Security.AccessControl.FileSecurity
        $acl.SetSecurityDescriptorSddlForm('O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)')
        Set-Acl "$dir\host_key" $acl
        $sshPort = Get-FreePort
        @"
Port $sshPort
ListenAddress 127.0.0.1
HostKey "$($dir -replace '\\', '/')/host_key"
AllowUsers $user
PasswordAuthentication yes
PubkeyAuthentication no
Subsystem sftp sftp-server.exe
"@ | Set-Content -Encoding ascii "$dir\sshd_config"
        # Manual start: nothing comes back after a reboot.
        New-Service winssh-sshd -BinaryPathName "`"$openssh\sshd.exe`" -f `"$dir\sshd_config`"" -StartupType Manual | Out-Null
        Start-Service winssh-sshd

        Write-Host '[4/4] Opening the Cloudflare tunnel...'
        $metrics = "127.0.0.1:$(Get-FreePort)"
        # Own config file, so an existing cloudflared config on this PC is ignored.
        'no-autoupdate: true' | Set-Content -Encoding ascii "$dir\cloudflared.yml"
        New-Service winssh-tunnel -BinaryPathName "`"$dir\cloudflared.exe`" tunnel --config `"$dir\cloudflared.yml`" --logfile `"$dir\cloudflared.log`" --metrics $metrics --url ssh://127.0.0.1:$sshPort" -StartupType Manual | Out-Null
        Start-Service winssh-tunnel
        $address = $null
        foreach ($i in 1..60) {
            Start-Sleep 1
            try {
                if ((Invoke-RestMethod "http://$metrics/ready").readyConnections) {
                    $address = (Invoke-RestMethod "http://$metrics/quicktunnel").hostname
                    break
                }
            } catch { }  # not listening yet
        }
        if (-not $address) { throw 'the tunnel did not come up within 60 seconds' }

        # The new name takes a while to appear in DNS, and asking too early gets "no such host" cached
        # for a minute. Ask Cloudflare's own name server, so no cache on this network is affected.
        $resolved = $false
        try {
            $nameServer = @(Resolve-DnsName trycloudflare.com -Type NS | Where-Object NameHost)[0].NameHost
            foreach ($i in 1..60) {
                if (Resolve-DnsName $address -Type A -Server $nameServer -DnsOnly -ErrorAction SilentlyContinue) { $resolved = $true; break }
                Start-Sleep 1
            }
        } catch { }  # direct DNS queries can be blocked; the tunnel itself still works
    } catch {
        Write-Host "Setup failed: $_" -ForegroundColor Red
        Get-Content "$dir\cloudflared.log" -Tail 5 -ErrorAction SilentlyContinue
        Invoke-Expression $stop
        return
    }

    Write-Host "`nReady. On your own computer (cloudflared must be installed there), run:`n" -ForegroundColor Green
    Write-Host "  ssh -o StrictHostKeyChecking=accept-new -o ProxyCommand=`"cloudflared access ssh --hostname %h`" $user@$address`n"
    Write-Host "  Password: $password`n"
    if (-not $resolved) { Write-Host "  If ssh says `"no such host`", wait a minute and try again.`n" }
    Write-Host 'Keep this window open. Closing it ends access and removes everything.' -ForegroundColor Yellow
    Write-Host 'To do that from inside the SSH session, run:'
    Write-Host "  powershell -c `"irm $base/stop.ps1 | iex`"`n"

    # Ctrl+C is for copying the password here, so it must not end access. Fails harmlessly without a console.
    try { [Console]::TreatControlCAsInput = $true } catch { }
    Wait-Process -Id (Get-CimInstance Win32_Service -Filter "Name='winssh-tunnel'").ProcessId -ErrorAction SilentlyContinue
    try { [Console]::TreatControlCAsInput = $false } catch { }
    Write-Host 'Access has ended. You can close this window.'
}
