# winssh: end access and remove everything setup.ps1 created, including the temporary
# account and its profile folder. Works on the PC itself and inside a winssh SSH session.
#   powershell -c "irm https://raw.githubusercontent.com/hkvn/winssh/main/stop.ps1 | iex"
& {
    $ErrorActionPreference = 'SilentlyContinue'  # parts may be missing; leftovers are checked at the end
    $base = 'https://raw.githubusercontent.com/hkvn/winssh/main'
    $dir = "$env:ProgramFiles\winssh"
    $user = 'winssh-temp'

    $me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Host 'Click Yes on the Windows prompt. Cleanup continues in the new window.'
        Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile -NoExit -ExecutionPolicy Bypass -Command `"irm $base/stop.ps1 | iex`""
        return
    }

    if ($env:USERNAME -eq $user) {
        # Cleanup kills this session, so start the task from setup.ps1, which runs outside the session.
        schtasks /run /tn winssh-stop | Out-Null
        if ($LASTEXITCODE) { Write-Warning 'Could not start the cleanup. Restart the PC to remove winssh.' }
        else { Write-Host 'Removing winssh. This session will now disconnect.' }
        return
    }

    # Stop the tasks first, or they would start another cleanup later and remove a newer setup.
    # As SYSTEM this script is the winssh-stop task itself.
    if (-not [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) { schtasks /end /tn winssh-stop 2>&1 | Out-Null }
    schtasks /end /tn winssh-watch 2>&1 | Out-Null
    schtasks /delete /tn winssh-watch /f 2>&1 | Out-Null

    $installed = Test-Path $dir
    Get-Process | Where-Object { $_.Path -like "$dir\*" } | Stop-Process -Force
    foreach ($name in 'winssh-tunnel', 'winssh-sshd') { sc.exe delete $name | Out-Null }

    $sid = (New-Object Security.Principal.NTAccount "$env:COMPUTERNAME\$user").Translate([Security.Principal.SecurityIdentifier]).Value
    if ($sid) {
        taskkill /F /FI "USERNAME eq $user" | Out-Null
        foreach ($i in 1..10) {  # Windows needs a moment to unload the profile
            $userProfile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'"
            if (-not $userProfile) { break }
            $userProfile | Remove-CimInstance
            Start-Sleep 1
        }
        net user $user /delete | Out-Null
    }

    if ((Test-Path "$dir\created-programdata-ssh") -and -not (Get-Service sshd)) { Remove-Item "$env:ProgramData\ssh" -Recurse -Force }
    foreach ($i in 1..10) {  # files stay locked until the killed processes are gone
        if (-not (Test-Path $dir)) { break }
        Remove-Item $dir -Recurse -Force
        Start-Sleep 1
    }
    schtasks /delete /tn winssh-stop /f 2>&1 | Out-Null

    $left = @(Get-Service winssh-*) + @(Get-LocalUser $user) + @(Get-Item $dir) + @(Get-Item "$env:SystemDrive\Users\$user*") | Where-Object { $_ }
    if ($left) { Write-Warning "winssh could not remove: $($left -join ', '). Restart the PC and run this again." }
    elseif ($installed) { Write-Host 'winssh removed.' }
}
