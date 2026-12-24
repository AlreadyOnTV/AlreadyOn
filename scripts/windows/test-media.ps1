# Platform: Windows. Exercise shipped CPU media capabilities using temporary synthetic files.
param(
    [Parameter(Mandatory=$true)][string]$Directory,
    [Parameter(Mandatory=$true)][string]$Av1Fixture,
    [Parameter(Mandatory=$true)][string]$PlaybackTests
)
$ErrorActionPreference = 'Stop'
$ffmpeg = Join-Path $Directory 'ffmpeg.exe'
$ffprobe = Join-Path $Directory 'ffprobe.exe'
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('alreadyon-media-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $temporary | Out-Null
$originalPath = $env:PATH
function Invoke-Media([string[]]$Arguments) {
    & $ffmpeg -nostdin -hide_banner -v error @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Windows media command failed: $Arguments" }
}
try {
    $h264 = Join-Path $temporary 'h264.mp4'
    Invoke-Media @('-f','lavfi','-i','testsrc2=size=128x72:rate=5:duration=1',
        '-f','lavfi','-i','sine=frequency=440:duration=1','-c:v','libx264','-c:a','aac',$h264)
    & $ffprobe -v error -show_streams $h264
    if ($LASTEXITCODE -ne 0) { throw 'Windows FFprobe failed' }
    Invoke-Media @('-i',$h264,'-frames:v','1', (Join-Path $temporary 'thumbnail.png'))
    $hevc = Join-Path $temporary 'hdr.mkv'
    Invoke-Media @('-f','lavfi','-i','testsrc2=size=128x72:rate=5:duration=1',
        '-pix_fmt','yuv420p10le','-c:v','libx265','-preset','ultrafast',
        '-x265-params','pools=1:frame-threads=1:log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc',$hevc)
    $hdr = & $ffprobe -v error -show_entries stream=pix_fmt,color_primaries,color_transfer,color_space -of json $hevc | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $hdr.streams[0].pix_fmt -ne 'yuv420p10le' -or
        $hdr.streams[0].color_primaries -ne 'bt2020' -or $hdr.streams[0].color_transfer -ne 'smpte2084' -or
        $hdr.streams[0].color_space -ne 'bt2020nc') { throw 'Windows HEVC fixture lacks the required 10-bit HDR metadata' }
    Invoke-Media @('-i',$hevc,'-vf',
        'zscale=t=linear:npl=100,format=gbrpf32le,tonemap=tonemap=hable,zscale=p=bt709:t=bt709:m=bt709:r=tv,format=yuv420p',
        '-c:v','libx264','-f','null','-')
    Invoke-Media @('-i',$Av1Fixture,'-c:v','libx264','-f','null','-')
    $env:PATH = "$Directory;$originalPath"
    $output = & $PlaybackTests '-test.run=^(TestRunnerRealFFmpeg|TestHDRToneMappedConversionRealFFmpeg|TestHDRToneMapWithOnlyTheTransferTaggedRealFFmpeg|TestScheduledOffsetRealFFmpeg|TestReadBurstRealFFmpeg|TestExtractSubtitlesRealFFmpeg|TestHLSOriginSharingViolation)$' '-test.v' '-test.timeout=5m'
    $result = $LASTEXITCODE
    Write-Output $output
    if ($result -ne 0 -or ($output -match '--- SKIP:')) {
        throw 'Required native Windows playback tests failed or skipped'
    }
    Write-Output 'PASS: H.264/AAC, FFprobe, PNG, 10-bit HEVC, CPU HDR tone mapping and AV1 decode'
} finally {
    $env:PATH = $originalPath
    Remove-Item -LiteralPath $temporary -Recurse -Force
}
