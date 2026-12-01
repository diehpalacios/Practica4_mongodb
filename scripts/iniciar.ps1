$ErrorActionPreference = "Stop"

$ProjectDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$ConfigFile = Join-Path $ProjectDir "src\main\resources\config.properties"
$ExampleFile = Join-Path $ProjectDir "src\main\resources\config.properties.example"

function Stop-WithMessage([string]$Message) {
    throw $Message
}

function Get-RequiredCommand([string]$Name, [string]$InstallHint) {
    $Command = Get-Command $Name -ErrorAction SilentlyContinue
    if ($null -eq $Command) {
        Stop-WithMessage "No se encontró $Name. $InstallHint"
    }
    return $Command.Source
}

function Read-ProjectProperties([string]$Path) {
    $Properties = @{}
    foreach ($Line in Get-Content -LiteralPath $Path) {
        $TrimmedLine = $Line.Trim()
        if (-not $TrimmedLine -or $TrimmedLine.StartsWith("#") -or $TrimmedLine.StartsWith("!")) {
            continue
        }
        $Separator = $TrimmedLine.IndexOf("=")
        if ($Separator -gt 0) {
            $Key = $TrimmedLine.Substring(0, $Separator).Trim()
            $Value = $TrimmedLine.Substring($Separator + 1).Trim()
            $Properties[$Key] = $Value
        }
    }
    return $Properties
}

function Test-MongoTcp([string]$HostName, [int]$Port) {
    $Client = [System.Net.Sockets.TcpClient]::new()
    try {
        $ConnectTask = $Client.ConnectAsync($HostName, $Port)
        if (-not $ConnectTask.Wait(2000)) {
            return $false
        }
        return $Client.Connected
    }
    catch {
        return $false
    }
    finally {
        $Client.Dispose()
    }
}

try {
    $JavaCommand = Get-RequiredCommand "java" "Instala un JDK 21 o superior."
    $JavacCommand = Get-RequiredCommand "javac" "Instala un JDK 21 o superior, no solo el JRE."

    $JavaVersionOutput = (& $JavaCommand -version 2>&1 | Out-String)
    if ($JavaVersionOutput -notmatch 'version "(\d+)') {
        Stop-WithMessage "No se pudo determinar la versión de Java."
    }
    $JavaVersion = [int]$Matches[1]
    if ($JavaVersion -lt 21) {
        Stop-WithMessage "Se necesita Java 21 o superior; versión detectada: $JavaVersion."
    }

    $JavacVersionOutput = (& $JavacCommand -version 2>&1 | Out-String)
    if ($JavacVersionOutput -notmatch 'javac (\d+)') {
        Stop-WithMessage "No se pudo determinar la versión del compilador javac."
    }
    if ([int]$Matches[1] -lt 21) {
        Stop-WithMessage "Se necesita un JDK 21 o superior."
    }

    if (-not (Test-Path -LiteralPath $ConfigFile)) {
        Copy-Item -LiteralPath $ExampleFile -Destination $ConfigFile
        Stop-WithMessage "Se creó src\main\resources\config.properties. Completa las credenciales de MongoDB y vuelve a iniciar."
    }

    $MavenCommand = Get-RequiredCommand "mvn" "Instala Apache Maven y añádelo al PATH."
    $MongoShellCommand = Get-RequiredCommand "mongosh" "Instala MongoDB Shell y añádelo al PATH."

    $Properties = Read-ProjectProperties $ConfigFile
    $User = [string]$Properties["mongo.user"]
    $Password = [string]$Properties["mongo.password"]
    $MongoHost = [string]$Properties["mongo.host"]
    $MongoPortText = [string]$Properties["mongo.port"]
    $AuthDatabase = [string]$Properties["mongo.authDb"]
    $DatabaseName = [string]$Properties["mongo.database"]

    if (-not $MongoHost) { $MongoHost = "localhost" }
    if (-not $MongoPortText) { $MongoPortText = "27017" }
    if (-not $AuthDatabase) { $AuthDatabase = "admin" }
    if (-not $DatabaseName) { $DatabaseName = "AD_refugio" }

    if (-not $User -or -not $Password -or $User.StartsWith("TU_") -or $Password.StartsWith("TU_")) {
        Stop-WithMessage "Configura mongo.user y mongo.password en src\main\resources\config.properties."
    }
    $MongoPort = 0
    if (-not [int]::TryParse($MongoPortText, [ref]$MongoPort) -or $MongoPort -lt 1 -or $MongoPort -gt 65535) {
        Stop-WithMessage "mongo.port no es un puerto válido."
    }
    if (-not $DatabaseName -or -not $AuthDatabase) {
        Stop-WithMessage "mongo.database y mongo.authDb no pueden estar vacíos."
    }

    if ($MongoHost.Contains(":") -and -not $MongoHost.StartsWith("[")) {
        $UriHost = "[$MongoHost]"
    }
    else {
        $UriHost = $MongoHost
    }
    $EncodedUser = [Uri]::EscapeDataString($User)
    $EncodedPassword = [Uri]::EscapeDataString($Password)
    $EncodedDatabase = [Uri]::EscapeDataString($DatabaseName)
    $EncodedAuthDatabase = [Uri]::EscapeDataString($AuthDatabase)
    $MongoUri = "mongodb://${EncodedUser}:${EncodedPassword}@${UriHost}:${MongoPort}/${EncodedDatabase}?authSource=${EncodedAuthDatabase}"

    if (-not (Test-MongoTcp $MongoHost $MongoPort)) {
        if ($MongoHost -notin @("localhost", "127.0.0.1", "::1")) {
            Stop-WithMessage "MongoDB no responde en ${MongoHost}:${MongoPort}. Inicia el servidor y vuelve a intentarlo."
        }

        $MongoService = Get-Service -Name "MongoDB" -ErrorAction SilentlyContinue
        if ($null -eq $MongoService) {
            Stop-WithMessage "MongoDB no responde y no existe el servicio Windows 'MongoDB'. Inicia MongoDB Community Server manualmente."
        }
        if ($MongoService.Status -ne "Running") {
            Write-Host "Iniciando el servicio MongoDB..."
            try {
                Start-Service -Name "MongoDB"
            }
            catch {
                Stop-WithMessage "No se pudo iniciar MongoDB. Abre PowerShell como administrador o inicia el servicio manualmente."
            }
        }

        $MongoReady = $false
        for ($Attempt = 0; $Attempt -lt 30; $Attempt++) {
            if (Test-MongoTcp $MongoHost $MongoPort) {
                $MongoReady = $true
                break
            }
            Start-Sleep -Seconds 1
        }
        if (-not $MongoReady) {
            Stop-WithMessage "MongoDB no quedó disponible en ${MongoHost}:${MongoPort}."
        }
    }

    & $MongoShellCommand $MongoUri --quiet --eval 'if (db.runCommand({ ping: 1 }).ok !== 1) quit(1)' *> $null
    if ($LASTEXITCODE -ne 0) {
        Stop-WithMessage "MongoDB responde, pero la autenticación o la configuración no es válida."
    }

    Write-Host "Inicializando datos de ejemplo sin borrar datos existentes..."
    & $MongoShellCommand $MongoUri --quiet --file (Join-Path $ProjectDir "scripts\init_mongodb.js")
    if ($LASTEXITCODE -ne 0) {
        Stop-WithMessage "Falló la inicialización de MongoDB."
    }

    Write-Host "Compilando e iniciando la aplicación..."
    Push-Location $ProjectDir
    try {
        & $MavenCommand -f (Join-Path $ProjectDir "pom.xml") -DskipTests compile exec:java
        if ($LASTEXITCODE -ne 0) {
            Stop-WithMessage "Maven terminó con un error."
        }
    }
    finally {
        Pop-Location
    }
}
catch {
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
