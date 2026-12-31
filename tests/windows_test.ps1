$ErrorActionPreference = 'Stop'
if (-not $env:RUNNER_TEMP) { $env:RUNNER_TEMP = [System.IO.Path]::GetTempPath() }
$root = Split-Path -Parent $PSScriptRoot

function Fail([string]$message) {
    Write-Host "::error::$message"
    exit 1
}

function ErrorText($lines) {
    $hits = $lines | Where-Object { $_ -match '(?i)error|fatal|cannot|failed' }
    if (-not $hits) { $hits = $lines | Select-Object -Last 6 }
    return ($hits -join ' | ')
}

Push-Location $root
try {
    $tmp = Join-Path $env:RUNNER_TEMP "tangent-ci"
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $log = Join-Path $tmp "windows-test.log"
    Set-Content -Path $log -Value "windows test log"

    Get-ChildItem -Path . -Filter "*_test.goose" | Sort-Object Name | ForEach-Object {
        $name = $_.Name
        Write-Host "== $name"
        $exe = Join-Path $tmp ($_.BaseName + ".exe")
        $out = & goose build $_.FullName -o $exe 2>&1
        $rc = $LASTEXITCODE
        $out | Write-Host
        $out | Out-File -FilePath $log -Append -Encoding utf8
        if ($rc -ne 0) {
            Fail "goose build $name failed with exit code ${rc}: $(ErrorText $out)"
        }
        $out = & $exe 2>&1
        $rc = $LASTEXITCODE
        $out | Write-Host
        $out | Out-File -FilePath $log -Append -Encoding utf8
        if ($rc -ne 0) {
            Fail "$name failed with exit code ${rc}: $(ErrorText $out)"
        }
    }

    Write-Host "== headless daemon smoke"
    $bin = Join-Path $tmp "tangent.exe"
    $out = & (Join-Path $root "build.ps1") -Out $bin 2>&1
    $rc = $LASTEXITCODE
    $out | Write-Host
    $out | Out-File -FilePath $log -Append -Encoding utf8
    if ($rc -ne 0) { Fail "goose build tangent.goose failed with exit code $rc" }

    $data = Join-Path $tmp "events.jsonl"
    $out = & $bin run --headless --ticks 3 --data $data 2>&1
    $rc = $LASTEXITCODE
    $out | Write-Host
    $out | Out-File -FilePath $log -Append -Encoding utf8
    if ($rc -ne 0) { Fail "tangent.exe headless smoke failed with exit code $rc" }
    if (Select-String -Path $data -Pattern '"event":"start"' -Quiet) { Fail "idle start must not open a work span" }
    if (-not (Select-String -Path $data -Pattern '"event":"stop"' -Quiet)) { Fail "stop event missing" }
    $status = "$data.status"
    if (-not (Test-Path $status)) { Fail "status file missing" }
    if (-not (Select-String -Path $status -Pattern '"state":"idle"' -Quiet)) { Fail "idle state missing" }
    Write-Host "windows tests: ok"
} catch {
    Write-Host "::error::$($_.Exception.Message)"
    if ($log) { $_ | Out-File -FilePath $log -Append -Encoding utf8 }
    exit 1
} finally {
    Pop-Location
}
