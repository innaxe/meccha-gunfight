# MecchaGunfight auto update. Started hidden by the mod when the game starts.
# Downloads a newer version from GitHub; it takes effect at the next game start.
# Status (read by the mod): "same N", "updated N", "nowrite <reason>" (download fine, game folder not
# writable), "error <reason>" (network etc.). If the mod folder is not writable the status goes to %TEMP%.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$base = 'https://raw.githubusercontent.com/innaxe/meccha-gunfight/main/'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
function Set-Status($text) {
    try { Set-Content -Path (Join-Path $dir 'update_status.txt') -Value $text -Encoding ASCII }
    catch { Set-Content -Path (Join-Path $env:TEMP 'MecchaGunfight_update_status.txt') -Value $text -Encoding ASCII }
}
function Get-Text($name) {
    $u = $base + $name + '?t=' + [DateTime]::UtcNow.Ticks
    return (Invoke-WebRequest -UseBasicParsing -Uri $u -TimeoutSec 20 -Headers @{ 'Cache-Control' = 'no-cache' }).Content
}
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $vf = Join-Path $dir 'version.txt'
    $local = 0
    if (Test-Path $vf) { $local = [int]((Get-Content $vf -Raw).Trim()) }
    $remote = [int]((Get-Text 'version.txt').Trim())
    if ($remote -le $local) { Set-Status "same $local"; exit 0 }
    $files = @((Get-Text 'manifest.txt') -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    $tmp = Join-Path $env:TEMP 'MecchaGunfight_update'
    if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp }
    foreach ($f in $files) {
        if ($f -match '\.\.' -or $f -match ':' -or $f.StartsWith('/') -or $f.StartsWith('\')) { throw "bad path $f" }
        $out = Join-Path $tmp $f
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $out) | Out-Null
        $u = $base + $f + '?t=' + [DateTime]::UtcNow.Ticks
        Invoke-WebRequest -UseBasicParsing -Uri $u -OutFile $out -TimeoutSec 60
        if ((Get-Item $out).Length -lt 10) { throw "empty $f" }
    }
} catch {
    Set-Status ("error " + $_.Exception.Message)
    exit 1
}
try {
    foreach ($f in $files) {
        $dst = Join-Path $dir $f
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dst) | Out-Null
        Copy-Item -Force -Path (Join-Path $tmp $f) -Destination $dst
    }
    Set-Content -Path $vf -Value $remote -Encoding ASCII
    Set-Status "updated $remote"
} catch {
    Set-Status ("nowrite " + $_.Exception.Message)
}
Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
