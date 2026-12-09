# MecchaGunfight auto update. Started hidden by the mod when the game starts.
# Downloads a newer version from GitHub; it takes effect at the next game start.
# manifest.txt = "version N", then one "<sha256> <path>" line per file. The download server caches
# each file for up to 5 minutes on its own, so right after a release a file can still be the old
# one: every file must match its checksum or nothing is installed (it tries again next start).
# Status (read by the mod): "same N", "updated N", "nowrite <reason>" (downloaded fine, game folder
# not writable), "error <reason>" (network, stale cache...). Without write access to the mod folder
# the status goes to %TEMP%.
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
    $lines = @((Get-Text 'manifest.txt') -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    if ($lines.Count -lt 2 -or -not ($lines[0] -match '^version (\d+)$')) { throw 'bad manifest' }
    $remote = [int]$Matches[1]
    if ($remote -le $local) { Set-Status "same $local"; exit 0 }
    $files = @()
    foreach ($l in $lines[1..($lines.Count - 1)]) {
        if (-not ($l -match '^([0-9a-f]{64}) (\S+)$')) { throw "bad line $l" }
        $p = $Matches[2]
        if ($p -match '\.\.' -or $p -match ':' -or $p.StartsWith('/') -or $p.StartsWith('\')) { throw "bad path $p" }
        $files += [pscustomobject]@{ Hash = $Matches[1]; Path = $p }
    }
    $tmp = Join-Path $env:TEMP 'MecchaGunfight_update'
    if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp }
    foreach ($f in $files) {
        $out = Join-Path $tmp $f.Path
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $out) | Out-Null
        $u = $base + $f.Path + '?t=' + [DateTime]::UtcNow.Ticks
        Invoke-WebRequest -UseBasicParsing -Uri $u -OutFile $out -TimeoutSec 60
        $h = (Get-FileHash -Algorithm SHA256 -LiteralPath $out).Hash.ToLower()
        if ($h -ne $f.Hash) { throw ('stale ' + $f.Path + ' (server cache, retry next start)') }
    }
} catch {
    Set-Status ('error ' + $_.Exception.Message)
    exit 1
}
try {
    foreach ($f in $files) {
        $dst = Join-Path $dir $f.Path
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dst) | Out-Null
        Copy-Item -Force -LiteralPath (Join-Path $tmp $f.Path) -Destination $dst
    }
    Set-Content -Path $vf -Value $remote -Encoding ASCII
    Set-Status "updated $remote"
} catch {
    Set-Status ('nowrite ' + $_.Exception.Message)
}
Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
