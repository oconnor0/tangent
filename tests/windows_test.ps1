$ErrorActionPreference = 'Stop'
if (-not $env:RUNNER_TEMP) { $env:RUNNER_TEMP = [System.IO.Path]::GetTempPath() }
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    $tmp = Join-Path $env:RUNNER_TEMP "tangent-ci"
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null

    Get-ChildItem -Path . -Filter "*_test.goose" | Sort-Object Name | ForEach-Object {
        Write-Host "== $($_.Name)"
        $exe = Join-Path $tmp ($_.BaseName + ".exe")
        goose build $_.FullName -o $exe
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        & $exe
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    }

    Write-Host "== headless daemon smoke"
    $bin = Join-Path $tmp "tangent.exe"
    goose build tangent.goose -o $bin
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    $data = Join-Path $tmp "events.jsonl"
    & $bin run --headless --ticks 3 --data $data
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    if (-not (Select-String -Path $data -Pattern '"event":"start"' -Quiet)) { Write-Error "start event missing"; exit 1 }
    if (-not (Select-String -Path $data -Pattern '"event":"stop"' -Quiet)) { Write-Error "stop event missing"; exit 1 }
    Write-Host "windows tests: ok"
} finally {
    Pop-Location
}
