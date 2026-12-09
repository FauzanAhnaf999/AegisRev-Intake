param(
  [string]$PostgresBin = "C:\Program Files\PostgreSQL\18\bin"
)

$ErrorActionPreference = "Stop"
$projectRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$tempRoot = Join-Path $env:TEMP ("aegisrev-pg-test-" + [guid]::NewGuid().ToString("N"))
$portListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$portListener.Start()
$port = ([System.Net.IPEndPoint]$portListener.LocalEndpoint).Port
$portListener.Stop()
$serverStarted = $false

try {
  foreach ($binary in @("initdb.exe", "pg_ctl.exe", "createdb.exe", "psql.exe")) {
    if (-not (Test-Path (Join-Path $PostgresBin $binary))) {
      throw "Missing $binary under $PostgresBin"
    }
  }

  & (Join-Path $PostgresBin "initdb.exe") -D $tempRoot -U postgres --auth-local=trust --auth-host=trust
  if ($LASTEXITCODE -ne 0) { throw "initdb failed with exit code $LASTEXITCODE" }

  & (Join-Path $PostgresBin "pg_ctl.exe") -D $tempRoot -o "-p $port -h 127.0.0.1" -l (Join-Path $tempRoot "server.log") start
  if ($LASTEXITCODE -ne 0) { throw "pg_ctl start failed with exit code $LASTEXITCODE" }
  $serverStarted = $true

  & (Join-Path $PostgresBin "createdb.exe") -h 127.0.0.1 -p $port -U postgres aegisrev_migration_test
  if ($LASTEXITCODE -ne 0) { throw "createdb failed with exit code $LASTEXITCODE" }

  $env:DATABASE_URL = "postgres://postgres@127.0.0.1:$port/aegisrev_migration_test"
  Push-Location $projectRoot
  try {
    npm run migrate
    if ($LASTEXITCODE -ne 0) { throw "First migration run failed with exit code $LASTEXITCODE" }
    npm run migrate
    if ($LASTEXITCODE -ne 0) { throw "Second migration run failed with exit code $LASTEXITCODE" }
    npm test
    if ($LASTEXITCODE -ne 0) { throw "AegisRev tests failed with exit code $LASTEXITCODE" }
    npm run typecheck
    if ($LASTEXITCODE -ne 0) { throw "AegisRev typecheck failed with exit code $LASTEXITCODE" }
    npm run build
    if ($LASTEXITCODE -ne 0) { throw "AegisRev build failed with exit code $LASTEXITCODE" }
  } finally {
    Pop-Location
    Remove-Item Env:DATABASE_URL -ErrorAction SilentlyContinue
  }

  $verification = & (Join-Path $PostgresBin "psql.exe") -h 127.0.0.1 -p $port -U postgres -d aegisrev_migration_test -Atc "SELECT (SELECT count(*) FROM schema_migrations WHERE version = '001') || ':' || (SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name IN ('webhook_acceptance','orders','operation_status','integration_outbox'));"
  if ($LASTEXITCODE -ne 0 -or $verification.Trim() -ne "1:4") {
    throw "Migration verification failed; expected 1 applied migration and 4 app tables, got '$verification'"
  }
  Write-Output "PASS: migration applies once, re-runs safely, and creates all expected tables."
} finally {
  Remove-Item Env:DATABASE_URL -ErrorAction SilentlyContinue
  if ($serverStarted) {
    & (Join-Path $PostgresBin "pg_ctl.exe") -D $tempRoot -m fast stop
    if ($LASTEXITCODE -ne 0) { throw "pg_ctl stop failed; leaving the cluster directory in place: $tempRoot" }
  }
  if (Test-Path -LiteralPath $tempRoot) {
    $resolvedTarget = (Resolve-Path -LiteralPath $tempRoot).Path
    $resolvedTemp = (Resolve-Path -LiteralPath $env:TEMP).Path
    if ($resolvedTarget.StartsWith($resolvedTemp, [System.StringComparison]::OrdinalIgnoreCase) -and (Split-Path $resolvedTarget -Leaf).StartsWith("aegisrev-pg-test-")) {
      Remove-Item -LiteralPath $resolvedTarget -Recurse -Force
    } else {
      throw "Refusing to remove unexpected temporary path: $resolvedTarget"
    }
  }
}
