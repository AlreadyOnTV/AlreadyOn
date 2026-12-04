# First-logon provisioning for the local AlreadyOn development VM.
# Runs once from the unattend media created by scripts/windows/dev-vm.sh and
# enables key-only SSH so the Linux host can copy builds and run tests.
# Progress is logged to C:\Windows\Temp\alreadyon-dev-vm-setup.log.
$ErrorActionPreference = 'Stop'
Start-Transcript -Path 'C:\Windows\Temp\alreadyon-dev-vm-setup.log' -Append
$media = Split-Path -Parent $MyInvocation.MyCommand.Path
$user = '@@USER@@'
$hostAddress = '@@HOST_ADDRESS@@'

# Unattend-created local accounts otherwise expire after the default policy age.
Set-LocalUser -Name $user -PasswordNeverExpires $true

# NAT is reachable only from the host; Private allows the rules below to apply.
Get-NetConnectionProfile | Set-NetConnectionProfile -NetworkCategory Private

powercfg /change standby-timeout-ac 0
powercfg /change monitor-timeout-ac 0
powercfg /hibernate off

function Install-OpenSshServer {
    for ($attempt = 1; $attempt -le 10; $attempt++) {
        try {
            $capability = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
            if ($capability.State -eq 'Installed') { return }
            Add-WindowsCapability -Online -Name $capability.Name | Out-Null
            return
        } catch {
            Write-Warning "OpenSSH capability attempt $attempt failed: $_"
            Start-Sleep -Seconds 30
        }
    }
    # Feature-on-demand downloads can be unavailable; fall back to Microsoft's
    # signed Win32-OpenSSH MSI release.
    $release = Invoke-RestMethod 'https://api.github.com/repos/PowerShell/Win32-OpenSSH/releases/latest'
    $asset = $release.assets | Where-Object name -Match '^OpenSSH-Win64-v.*\.msi$' | Select-Object -First 1
    $msi = Join-Path $env:TEMP $asset.name
    Invoke-WebRequest $asset.browser_download_url -OutFile $msi
    $signature = Get-AuthenticodeSignature $msi
    if ($signature.Status -ne 'Valid') { throw "OpenSSH MSI signature is $($signature.Status)" }
    Start-Process msiexec.exe -ArgumentList '/i', "`"$msi`"", '/qn' -Wait
}

Install-OpenSshServer
New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -PropertyType String -Force `
    -Value 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' | Out-Null
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd

# Administrators read keys only from this file, which must not inherit ACLs.
$keys = 'C:\ProgramData\ssh\administrators_authorized_keys'
Copy-Item (Join-Path $media 'authorized_keys') $keys -Force
icacls $keys /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
$config = 'C:\ProgramData\ssh\sshd_config'
(Get-Content $config) -replace '^#?\s*PasswordAuthentication\s+\w+', 'PasswordAuthentication no' | Set-Content $config
if (-not (Select-String -Path $config -Pattern '^PasswordAuthentication no' -Quiet)) {
    Add-Content $config 'PasswordAuthentication no'
}
Restart-Service sshd

# SSH, ping and the AlreadyOn ports are opened to the Linux host only. These
# dev-only rules are named separately so installer firewall handling can still
# be tested independently.
Get-NetFirewallRule -Name 'AlreadyOnDevVM-*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -Name 'AlreadyOnDevVM-SSH' -DisplayName 'AlreadyOn dev VM: SSH from host' `
    -Direction Inbound -Protocol TCP -LocalPort 22 -RemoteAddress $hostAddress -Action Allow | Out-Null
New-NetFirewallRule -Name 'AlreadyOnDevVM-Ping' -DisplayName 'AlreadyOn dev VM: ping from host' `
    -Direction Inbound -Protocol ICMPv4 -IcmpType 8 -RemoteAddress $hostAddress -Action Allow | Out-Null
New-NetFirewallRule -Name 'AlreadyOnDevVM-Web' -DisplayName 'AlreadyOn dev VM: web/ACME from host' `
    -Direction Inbound -Protocol TCP -LocalPort 19900, 19902 -RemoteAddress $hostAddress -Action Allow | Out-Null
Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Disable-NetFirewallRule

Set-Content -Path 'C:\Windows\Temp\alreadyon-dev-vm-ready.txt' -Value (Get-Date -Format o)
Stop-Transcript
