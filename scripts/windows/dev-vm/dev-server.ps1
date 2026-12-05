# Guest side of `scripts/windows/dev-vm.sh deploy|start|stop|logs`.
# Development only: installed builds run as a Windows service instead.
# The server runs as a SYSTEM scheduled task rather than inside the SSH
# session, so it survives disconnects and the in-app restart can respawn it.
# Data uses the same %ProgramData%\AlreadyOn location as installed builds.
param(
    [Parameter(Mandatory)][ValidateSet('install', 'start', 'stop', 'logs', 'seed')][string]$Action,
    [string]$Archive,
    [int]$Tail = 100
)
$ErrorActionPreference = 'Stop'
$installDir = 'C:\AlreadyOn'
$dataDir = Join-Path $env:ProgramData 'AlreadyOn'
$log = Join-Path $dataDir 'dev-server.log'
$task = 'AlreadyOnDev'

function Stop-DevServer {
    Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
    Get-Process alreadyon-server, ffmpeg, ffprobe -ErrorAction SilentlyContinue | Stop-Process -Force
    for ($i = 0; $i -lt 20 -and (Get-Process alreadyon-server -ErrorAction SilentlyContinue); $i++) {
        Start-Sleep 1
    }
}

function Start-DevServer {
    New-Item -ItemType Directory -Force $dataDir | Out-Null
    foreach ($kind in 'tv_shows', 'movies', 'commercials') {
        New-Item -ItemType Directory -Force (Join-Path $env:PUBLIC "Videos\AlreadyOn\$kind") | Out-Null
    }
    $command = "/c `"`"$installDir\alreadyon-server.exe`" >> `"$log`" 2>&1`""
    $action = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument $command -WorkingDirectory $installDir
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $task -Action $action -Settings $settings -User SYSTEM -RunLevel Highest -Force | Out-Null
    Start-ScheduledTask -TaskName $task
    for ($i = 0; $i -lt 30; $i++) {
        if (Get-NetTCPConnection -LocalPort 19900 -State Listen -ErrorAction SilentlyContinue) {
            'AlreadyOn is listening on port 19900'
            return
        }
        Start-Sleep 1
    }
    Get-Content $log -Tail 40 -ErrorAction SilentlyContinue
    throw 'AlreadyOn did not start listening on port 19900'
}

# Generate a small synthetic library with the bundled FFmpeg (no real media).
function New-SyntheticLibrary {
    $root = Join-Path $env:PUBLIC 'Videos\AlreadyOn'
    $items = @(
        @{ Path = 'movies\Synthetic Sunrise (2001)\Synthetic Sunrise (2001).mkv'; Seconds = 360; Tone = 330 },
        @{ Path = 'movies\Synthetic Harbor (2004)\Synthetic Harbor (2004).mkv'; Seconds = 360; Tone = 392 }
    )
    foreach ($episode in 1..3) {
        $items += @{ Path = "tv_shows\Synthetic Show\Season 01\Synthetic Show - S01E0$episode.mkv"; Seconds = 240; Tone = 440 + 40 * $episode }
    }
    foreach ($spot in 1..3) {
        $items += @{ Path = "commercials\Synthetic Spot $spot.mkv"; Seconds = 30; Tone = 880 + 60 * $spot }
    }
    foreach ($item in $items) {
        $target = Join-Path $root $item.Path
        if (Test-Path $target) { continue }
        New-Item -ItemType Directory -Force (Split-Path $target) | Out-Null
        & "$installDir\ffmpeg.exe" -hide_banner -loglevel error -y `
            -f lavfi -i "testsrc2=size=1280x720:rate=30:duration=$($item.Seconds)" `
            -f lavfi -i "sine=frequency=$($item.Tone):duration=$($item.Seconds)" `
            -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac -b:a 128k $target
        if ($LASTEXITCODE) { throw "ffmpeg failed for $target" }
        "created $target"
    }
}

switch ($Action) {
    'install' {
        Stop-DevServer
        if (Test-Path $installDir) { Remove-Item -Recurse -Force $installDir }
        New-Item -ItemType Directory $installDir | Out-Null
        tar -xzf $Archive -C $installDir
        if ($LASTEXITCODE) { throw 'payload extraction failed' }
        Remove-Item $Archive
        Start-DevServer
    }
    'start' { Start-DevServer }
    'stop' { Stop-DevServer }
    'logs' { Get-Content $log -Tail $Tail }
    'seed' { New-SyntheticLibrary }
}
