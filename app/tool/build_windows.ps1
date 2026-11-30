# End-of-round build: rebuild agents -> collect assets -> build the Windows app.
#
#   powershell -ExecutionPolicy Bypass -File tool/build_windows.ps1
#
# Requires dart and flutter on PATH (the Flutter SDK's bin directory).
# If only app Dart code changed, `flutter build windows --debug` is enough.
#
# Kept ASCII-only on purpose: Windows PowerShell 5.1 reads .ps1 as ANSI
# without a BOM, so non-ASCII text would be garbled.
$ErrorActionPreference = 'Stop'

$app = Split-Path -Parent $PSScriptRoot      # app/
$root = Split-Path -Parent $app              # repo root
$agent = Join-Path $root 'packages\fs_agent'
$build = Join-Path $root 'build'

function Invoke-Step([string]$title, [scriptblock]$body) {
  Write-Host "==> $title"
  & $body
  if ($LASTEXITCODE -ne 0) {
    throw "$title failed (exit $LASTEXITCODE)"
  }
}

Push-Location $agent
try {
  Invoke-Step 'build windows agent' {
    dart compile exe bin/agent.dart -o (Join-Path $build 'fs-agent.exe')
  }
  Invoke-Step 'build linux-x64 agent' {
    dart compile exe bin/agent.dart --target-os linux --target-arch x64 `
      -o (Join-Path $build 'fs-agent-linux-x64')
  }
  Invoke-Step 'build linux-arm64 agent' {
    dart compile exe bin/agent.dart --target-os linux --target-arch arm64 `
      -o (Join-Path $build 'fs-agent-linux-arm64')
  }
} finally {
  Pop-Location
}

Push-Location $app
try {
  Invoke-Step 'collect agents into app assets' {
    dart run tool/collect_agents.dart
  }
  Invoke-Step 'build windows app' {
    flutter build windows --debug
  }
} finally {
  Pop-Location
}

$exe = Join-Path $app 'build\windows\x64\runner\Debug\fineshell.exe'
if (-not (Test-Path -LiteralPath $exe)) {
  throw "build output missing: $exe"
}
$size = [math]::Round((Get-Item -LiteralPath $exe).Length / 1MB, 1)
Write-Host "done: $exe ($size MB)"