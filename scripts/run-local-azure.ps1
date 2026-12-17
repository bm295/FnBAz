$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-DockerEngineType {
    $savedPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $engineType = docker info --format '{{.OSType}}' 2>$null
        if ($LASTEXITCODE -eq 0) { return $engineType }
    }
    finally { $ErrorActionPreference = $savedPreference }
}

Push-Location (Split-Path $PSScriptRoot -Parent)
$settingNames = @('Database__Provider', 'Database__ApplyMigrationsOnStartup', 'ConnectionStrings__DefaultConnection', 'ASPNETCORE_ENVIRONMENT')
$previousSettings = @{}
foreach ($name in $settingNames) {
    $previousSettings[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}

try {
    foreach ($command in @('docker', 'dotnet')) {
        if (-not (Get-Command $command -ErrorAction SilentlyContinue)) {
            throw "Install $command before running this script (Docker Desktop and .NET 10 SDK are required)."
        }
    }
    $engineType = Get-DockerEngineType
    if (-not $engineType) {
        $dockerDesktop = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
        if (-not (Test-Path -LiteralPath $dockerDesktop)) {
            throw 'Start a Docker engine with Linux container support, then run this script again.'
        }
        Write-Host 'Starting Docker Desktop; waiting for the engine...'
        Start-Process -FilePath $dockerDesktop -WindowStyle Hidden
        $deadline = (Get-Date).AddSeconds(120)
        do {
            Start-Sleep -Seconds 3
            $engineType = Get-DockerEngineType
            $dockerReady = [bool]$engineType
        } until ($dockerReady -or (Get-Date) -ge $deadline)
        if (-not $dockerReady) { throw 'Docker did not start within 120 seconds. Check Docker Desktop and WSL2.' }
    }
    if ($engineType -ne 'linux') { throw 'Switch Docker Desktop to Linux containers, then run this script again.' }
    if (-not (Test-Path -LiteralPath '.env')) {
        $randomBytes = New-Object byte[] 24
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($randomBytes) } finally { $rng.Dispose() }
        $generatedPassword = 'FnB1!' + [Convert]::ToBase64String($randomBytes)
        "MSSQL_SA_PASSWORD='$generatedPassword'`nSQL_PORT=1433" |
            Set-Content -LiteralPath '.env' -Encoding ASCII
        Write-Host 'Created .env with a generated local SQL password. Existing .env files are preserved.'
    }
    # Capture resolved settings in memory; never print the password/connection string.
    $configJson = docker compose config --format json
    if ($LASTEXITCODE -ne 0) { throw 'Cannot read Compose configuration. Check Docker Compose and .env.' }
    $config = ($configJson -join "`n") | ConvertFrom-Json
    $password = $config.services.sql.environment.MSSQL_SA_PASSWORD
    if ($password -eq 'ChangeThis_Local123!') {
        throw 'Replace the example MSSQL_SA_PASSWORD in .env with your own local password.'
    }
    $port = $config.services.sql.ports[0].published

    docker compose up -d --wait --wait-timeout 360 sql
    if ($LASTEXITCODE -ne 0) { throw 'SQL did not become healthy. Inspect docker compose logs --tail 80 sql.' }

    # Create the database explicitly: Azure SQL requires a master connection for this.
    "IF DB_ID(N'fnbmanager') IS NULL CREATE DATABASE [fnbmanager];`nGO" |
        docker compose exec -T sql sh -c 'SQLCMDPASSWORD=$MSSQL_SA_PASSWORD exec /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -d master -C -b -l 10'
    if ($LASTEXITCODE -ne 0) { throw 'Cannot create the local fnbmanager database.' }

    $connection = New-Object System.Data.Common.DbConnectionStringBuilder
    $connection['Server'] = "127.0.0.1,$port"
    $connection['Database'] = 'fnbmanager'
    $connection['User Id'] = 'sa'
    $connection['Password'] = $password
    $connection['Encrypt'] = 'True'
    $connection['TrustServerCertificate'] = 'True'
    $env:Database__Provider = 'AzureSql'
    $env:Database__ApplyMigrationsOnStartup = 'true'
    $env:ConnectionStrings__DefaultConnection = $connection.ConnectionString
    $env:ASPNETCORE_ENVIRONMENT = 'Development'

    Write-Host 'Starting FnB Manager at http://localhost:5000 (Azure SQL local). Press Ctrl+C to stop the app.'
    dotnet run --project FnBManager.csproj --no-launch-profile --urls http://localhost:5000
    if ($LASTEXITCODE -ne 0) { throw 'The application exited with an error.' }
}
finally {
    foreach ($name in $settingNames) {
        [Environment]::SetEnvironmentVariable($name, $previousSettings[$name], 'Process')
    }
    Pop-Location
}
