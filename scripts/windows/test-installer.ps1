# Platform: Windows. Destructive lifecycle checks only on a disposable, empty runner.
param([Parameter(Mandatory=$true)][string]$Directory)
$ErrorActionPreference = 'Stop'
$manifest = Get-Content (Join-Path $Directory 'windows-release.json') -Raw | ConvertFrom-Json
$installer = Join-Path $Directory $manifest.artifacts.exe.file
$data = Join-Path $env:ProgramData 'AlreadyOn'
$install = Join-Path $env:ProgramFiles 'AlreadyOn'
if ((Get-Service AlreadyOn -ErrorAction SilentlyContinue) -or (Test-Path $data) -or (Test-Path $install)) {
    throw 'Installer lifecycle tests require an empty disposable Windows machine.'
}
if ((Get-FileHash $installer -Algorithm SHA256).Hash.ToLowerInvariant() -ne $manifest.artifacts.exe.sha256) {
    throw 'Installer checksum mismatch'
}
if ($manifest.signing -ne 'unsigned' -or (Get-AuthenticodeSignature $installer).Status -ne 'NotSigned') {
    throw 'Installer must match the explicit unsigned release policy'
}
function Install-Server {
    $process = Start-Process $installer -ArgumentList '/S' -Wait -PassThru
    if ($process.ExitCode -ne 0) { throw "Installer exit code $($process.ExitCode)" }
    $deadline = (Get-Date).AddSeconds(90)
    do {
        Start-Sleep -Seconds 2
        $service = Get-Service AlreadyOn
    } until ($service.Status -eq 'Running' -or (Get-Date) -ge $deadline)
    if ($service.Status -ne 'Running') { throw 'Service did not start' }
    $deadline = (Get-Date).AddSeconds(90)
    do {
        & "$install\alreadyon-server.exe" tls health
        if ($LASTEXITCODE -eq 0) { return }
        Start-Sleep -Seconds 2
    } until ((Get-Date) -ge $deadline)
    throw 'Installed HTTPS server did not become healthy'
}
Install-Server
& "$PSScriptRoot/test-media.ps1" -Directory $install -Av1Fixture (Join-Path $Directory 'av1-fixture.mkv') -PlaybackTests (Join-Path $Directory 'playback.test.exe')
$service = Get-CimInstance Win32_Service -Filter "Name='AlreadyOn'"
if ($service.StartName -ne 'NT SERVICE\AlreadyOn' -or $service.StartMode -ne 'Auto') {
    throw 'Incorrect service identity or startup mode'
}
Get-NetFirewallRule -DisplayName AlreadyOn -ErrorAction Stop | Out-Null
$marker = Join-Path $data 'upgrade-test.txt'
Set-Content $marker 'synthetic upgrade fixture'
Install-Server
if ((Get-Content $marker) -ne 'synthetic upgrade fixture') { throw 'Upgrade lost state' }
Restart-Service AlreadyOn
& "$install\alreadyon-server.exe" access-key -h
if ($LASTEXITCODE -ne 0) { throw 'Administrative command dispatch failed' }
$ffmpeg = Join-Path $install 'ffmpeg.exe'
$media = Join-Path $env:TEMP 'alreadyon-installer-fixture.mp4'
& $ffmpeg -nostdin -v error -f lavfi -i 'testsrc2=size=320x240:rate=24:duration=2' -c:v libx264 -y $media
if ($LASTEXITCODE -ne 0) { throw 'Bundled FFmpeg encoding failed' }
& "$install\ffprobe.exe" -v error -show_streams $media
if ($LASTEXITCODE -ne 0) { throw 'Bundled FFprobe failed' }
Remove-Item $media
$process = Start-Process "$install\uninstall.exe" -ArgumentList '/S' -Wait -PassThru
if ($process.ExitCode -ne 0) { throw 'Uninstaller failed' }
$deadline = (Get-Date).AddSeconds(60)
while ((Test-Path "$install\alreadyon-server.exe") -and (Get-Date) -lt $deadline) { Start-Sleep 1 }
if ((Get-Service AlreadyOn -ErrorAction SilentlyContinue) -or (Test-Path "$install\alreadyon-server.exe")) {
    throw 'Uninstall left the service or executable behind'
}
if (-not (Test-Path $marker)) { throw 'Silent uninstall must retain state' }
if (Get-NetFirewallRule -DisplayName AlreadyOn -ErrorAction SilentlyContinue) { throw 'Firewall rule was not removed' }
Write-Output 'PASS: installer, upgrade, identity, HTTPS, CLI, media tools and data-preserving uninstall'
