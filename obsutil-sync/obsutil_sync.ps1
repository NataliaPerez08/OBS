# obsutil_sync.ps1
# Objetivo: Sincronizar una carpeta local hacia un bucket de Huawei Cloud OBS
#           usando UNICAMENTE obsutil. NO crea la tarea programada: el usuario
#           la crea manualmente. Al finalizar el sync publica
#           una notificacion via Huawei Cloud SMN (correo/SMS) indicando si
#           la sincronizacion fue exitosa o fallo.
#
# Configuracion via .env (junto al script) o parametros. Ver .env.example.

param(
  [string]$LogFile         = "C:\Users\Administrator\Documents\obsutil_sync.log",
  [string]$HwCloudRegion   = "la-north-2",                       # Region donde esta el topic SMN
  [string]$HwCloudEndpoint = "",                                 # Opcional. Si se omite se usa https://smn.<region>.myhuaweicloud.com
  [string]$AccessKey       = "",                                 # AK (si vacio se toma de HWCLOUD_ACCESS_KEY)
  [string]$SecretKey       = "",                                 # SK (si vacio se toma de HWCLOUD_SECRET_KEY)
  [string]$ProjectId       = "",                                 # Project ID (si vacio se toma de HWCLOUD_PROJECT_ID)
  [string]$TopicUrn        = "",                                 # URN del topic SMN (si vacio se toma de HWCLOUD_SMN_TOPIC_URN)
  [string]$ObsUtilPath     = "C:\Users\n00928143\Downloads\obsutil_windows_amd64\obsutil_windows_amd64_5.8.3\obsutil.exe", # Ruta al ejecutable obsutil
  [string]$SourceDir       = "",                                 # Carpeta local a sincronizar (si vacio se toma de OBSUTIL_SYNC_SOURCE)
  [string]$Bucket          = "",                                 # Bucket destino obs://<bucket> (si vacio se toma de OBSUTIL_SYNC_BUCKET)
  [string]$ObsUtilEndpoint = "obs.la-north-2.myhuaweicloud.com", # Endpoint OBS usado para configurar obsutil
  [switch]$DryRun,                                               # Solo prueba: muestra que se subiria sin subir nada
  [switch]$NoNotify                                              # Omitir la notificacion SMN
)

# ── Cargar .env (junto al script) si las variables no estan definidas ───
function Read-EnvFile {
  $envFile = Join-Path $PSScriptRoot ".env"
  if (-not (Test-Path -LiteralPath $envFile)) { return }
  foreach ($line in Get-Content -LiteralPath $envFile) {
    if ($line -match "^\s*([^#=][^=]*)=(.*)$") {
      $name = $matches[1].Trim()
      $value = $matches[2].Trim()
      if (-not [Environment]::GetEnvironmentVariable($name, "Process")) {
        [Environment]::SetEnvironmentVariable($name, $value, "Process")
      }
    }
  }
}
Read-EnvFile

# ── Resolver config (parametro > env) ─────────────────────────────────
if (-not $AccessKey) { $AccessKey = $env:HWCLOUD_ACCESS_KEY }
if (-not $SecretKey) { $SecretKey = $env:HWCLOUD_SECRET_KEY }
if (-not $ProjectId) { $ProjectId = $env:HWCLOUD_PROJECT_ID }
if (-not $TopicUrn)  { $TopicUrn  = $env:HWCLOUD_SMN_TOPIC_URN }
if (-not $SourceDir) { $SourceDir = $env:OBSUTIL_SYNC_SOURCE }
if (-not $Bucket)    { $Bucket    = $env:OBSUTIL_SYNC_BUCKET }

# ── Funciones auxiliares ──────────────────────────────────────────────

function Write-Log($msg) {
  $ts = (Get-Date).ToString("s")
  try {
    "$ts | $msg" | Out-File -Append $LogFile -Encoding UTF8
  } catch {
    $fallback = Join-Path $PSScriptRoot "obsutil_sync.log"
    "$ts | $msg" | Out-File -Append $fallback -Encoding UTF8
  }
}

function Get-Sha256Hex {
  param([byte[]]$Bytes)
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {
    $hash = $sha.ComputeHash($Bytes)
    return ($hash | ForEach-Object { $_.ToString("x2") }) -join ""
  } finally { $sha.Dispose() }
}

function Get-HmacSha256Hex {
  param([string]$Key, [string]$Text)
  $hmac = New-Object System.Security.Cryptography.HMACSHA256
  try {
    $hmac.Key = [System.Text.Encoding]::UTF8.GetBytes($Key)
    $hash = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
    return ($hash | ForEach-Object { $_.ToString("x2") }) -join ""
  } finally { $hmac.Dispose() }
}

function Get-HwCanonicalUri {
  param([string]$Path)
  $encoded = ($Path.Split("/") | ForEach-Object { [System.Uri]::EscapeDataString($_) }) -join "/"
  if (-not $encoded.EndsWith("/")) { $encoded += "/" }
  return $encoded
}

# Publica una notificacion en el topic SMN (firma SDK-HMAC-SHA256, Signature V3).
function Send-SmnNotification {
  param([string]$Subject, [string]$Message)

  if ($NoNotify) {
    Write-Log "INFO | SMN omitido (-NoNotify). Asunto: $Subject"
    return
  }
  if (-not $AccessKey -or -not $SecretKey -or -not $ProjectId -or -not $TopicUrn) {
    Write-Log "WARN | SMN: Faltan credenciales/configuracion (AccessKey, SecretKey, ProjectId, TopicUrn). Notificacion omitida."
    return
  }

  try {
    $smnHost = $HwCloudEndpoint
    if (-not $smnHost) { $smnHost = "smn.$HwCloudRegion.myhuaweicloud.com" }
    $smnHost = $smnHost -replace "^https?://", ""

    $uri = "https://$smnHost/v2/$ProjectId/notifications/topics/$TopicUrn/publish"

    $payload    = @{ subject = $Subject; message = $Message } | ConvertTo-Json -Compress
    $sdkDate    = (Get-Date).ToUniversalTime().ToString("yyyyMMddTHHmmssZ")
    $canonicalUri = Get-HwCanonicalUri "/v2/$ProjectId/notifications/topics/$TopicUrn/publish"

    $signedHeaders    = "content-type;host;x-sdk-date"
    $canonicalHeaders = "content-type:application/json;charset=utf-8`nhost:$smnHost`nx-sdk-date:$sdkDate`n"

    $payloadHash = Get-Sha256Hex ([System.Text.Encoding]::UTF8.GetBytes($payload))
    $canonicalRequest = "POST`n$canonicalUri`n`n$canonicalHeaders`n$signedHeaders`n$payloadHash"

    $hashedCanonicalRequest = Get-Sha256Hex ([System.Text.Encoding]::UTF8.GetBytes($canonicalRequest))
    $stringToSign = "SDK-HMAC-SHA256`n$sdkDate`n$hashedCanonicalRequest"

    $signature = Get-HmacSha256Hex -Key $SecretKey -Text $stringToSign

    $authorization = "SDK-HMAC-SHA256 Access=$AccessKey, SignedHeaders=$signedHeaders, Signature=$signature"

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $httpRequest = [System.Net.HttpWebRequest]::Create($uri)
    $httpRequest.Method = "POST"
    $httpRequest.Host = $smnHost
    $httpRequest.ContentType = "application/json;charset=utf-8"
    $httpRequest.Headers["X-Sdk-Date"] = $sdkDate
    $httpRequest.Headers["Authorization"] = $authorization
    $httpRequest.Timeout = 30000

    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
    $httpRequest.ContentLength = $bodyBytes.Length
    $reqStream = $httpRequest.GetRequestStream()
    $reqStream.Write($bodyBytes, 0, $bodyBytes.Length)
    $reqStream.Close()

    $statusCode = 0
    $respBody = ""
    try {
      $httpResponse = $httpRequest.GetResponse()
      $statusCode = [int]$httpResponse.StatusCode
      $respReader = New-Object System.IO.StreamReader($httpResponse.GetResponseStream())
      $respBody = $respReader.ReadToEnd()
      $respReader.Close()
      $httpResponse.Close()
    } catch [System.Net.WebException] {
      $wex = $_.Exception
      if ($wex.Response) {
        $statusCode = [int]$wex.Response.StatusCode
        $errReader = New-Object System.IO.StreamReader($wex.Response.GetResponseStream())
        $respBody = $errReader.ReadToEnd()
        $errReader.Close()
        $wex.Response.Close()
      } else {
        $respBody = $wex.Message
      }
    }

    if ($statusCode -ge 200 -and $statusCode -lt 300) {
      Write-Log "INFO | SMN notificacion publicada (HTTP $statusCode): $Subject"
    } else {
      Write-Log "ERROR | SMN HTTP $statusCode. Respuesta: $respBody"
    }
  } catch {
    Write-Log "ERROR | Fallo publicacion SMN: $($_.Exception.Message)"
  }
}

# ── Datos del host ────────────────────────────────────────────────────

$HostName  = $env:COMPUTERNAME
$TimeStamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")

# ── 1) Validaciones previas ───────────────────────────────────────────

if (-not $SourceDir) {
  Write-Log "ERROR | No se definio la carpeta origen (SourceDir / OBSUTIL_SYNC_SOURCE)."
  Write-Host "ERROR | No se definio la carpeta origen (SourceDir / OBSUTIL_SYNC_SOURCE)."
  exit 1
}
if (-not (Test-Path -LiteralPath $SourceDir)) {
  Write-Log "ERROR | La carpeta origen no existe: $SourceDir"
  Write-Host "ERROR | La carpeta origen no existe: $SourceDir"
  exit 1
}
if (-not $Bucket) {
  Write-Log "ERROR | No se definio el bucket destino (Bucket / OBSUTIL_SYNC_BUCKET)."
  Write-Host "ERROR | No se definio el bucket destino (Bucket / OBSUTIL_SYNC_BUCKET)."
  exit 1
}
if (-not (Test-Path -LiteralPath $ObsUtilPath)) {
  Write-Log "ERROR | No se encuentra obsutil: $ObsUtilPath"
  Write-Host "ERROR | No se encuentra obsutil: $ObsUtilPath"
  exit 1
}

# ── 2) Configurar obsutil (AK/SK/endpoint) ────────────────────────────

$configFile = Join-Path $env:USERPROFILE ".obsutilconfig"
if (Test-Path -LiteralPath $configFile) {
  $cfgContent = Get-Content -LiteralPath $configFile -Raw
  $ep    = [regex]::Match($cfgContent, "(?m)^\s*endpoint\s*=\s*(\S+)\s*$").Groups[1].Value
  $akVal = [regex]::Match($cfgContent, "(?m)^\s*ak\s*=\s*(\S*)\s*$").Groups[1].Value
  $skVal = [regex]::Match($cfgContent, "(?m)^\s*sk\s*=\s*(\S*)\s*$").Groups[1].Value
  $configured = ($ep -and $ep -ne "http://your-endpoint" -and $akVal -and -not $akVal.StartsWith("*") -and $skVal -and -not $skVal.StartsWith("*"))
} else {
  $configured = $false
}

if (-not $configured) {
  if (-not $AccessKey -or -not $SecretKey) {
    Write-Log "ERROR | obsutil no configurado y faltan AccessKey/SecretKey para configurarlo."
    Write-Host "ERROR | obsutil no configurado y faltan AccessKey/SecretKey para configurarlo."
    exit 1
  }
  try {
    $lines = @(
      "endpoint=https://$ObsUtilEndpoint",
      "ak=$AccessKey",
      "sk=$SecretKey",
      "token="
    )
    [System.IO.File]::WriteAllLines($configFile, $lines, (New-Object System.Text.UTF8Encoding($false)))
    Write-Log "INFO | obsutil configurado (endpoint https://$ObsUtilEndpoint)."
  } catch {
    Write-Log "ERROR | No se pudo escribir la configuracion de obsutil: $($_.Exception.Message)"
    Write-Host "ERROR | No se pudo escribir la configuracion de obsutil: $($_.Exception.Message)"
    exit 1
  }
} else {
  Write-Log "INFO | obsutil ya estaba configurado."
}

# ── 3) Ejecutar el sync con obsutil ───────────────────────────────────

$obsArgs = @("sync", $SourceDir, "obs://$Bucket")
if ($DryRun) { $obsArgs += "-dryRun" }

$mode = if ($DryRun) { "DRYRUN" } else { "SYNC" }
Write-Log "INFO | $mode iniciado: obsutil $($obsArgs -join ' ') en $HostName"
Write-Host "$mode iniciado: obsutil $($obsArgs -join ' ')"

$output = & $ObsUtilPath @obsArgs 2>&1 | ForEach-Object { "$_" }
$exitCode = $LASTEXITCODE
$outputText = ($output | Out-String).Trim()

foreach ($line in @($output)) { Write-Log "OBSUTIL | $line" }
Write-Log "INFO | obsutil finalizo con codigo de salida $exitCode"
Write-Host $outputText

# ── 4) Notificar el resultado via SMN ─────────────────────────────────

$success = ($exitCode -eq 0)

if ($success) {
  $subject = "[OBS Sync] EXITO - Sync completado en $HostName"
  $body    = @"
Host: $HostName
Fecha/Hora: $TimeStamp
Modo: $mode

La sincronizacion con obsutil finalizo EXITOSAMENTE.

Detalle:
  - Origen: $SourceDir
  - Destino: obs://$Bucket
  - Comando: obsutil $($obsArgs -join ' ')
  - Codigo de salida: $exitCode
"@
} else {
  $subject = "[OBS Sync] FALLA - Sync con error en $HostName"
  $body    = @"
Host: $HostName
Fecha/Hora: $TimeStamp
Modo: $mode

La sincronizacion con obsutil FALLO.

Detalle del error:
  - Origen: $SourceDir
  - Destino: obs://$Bucket
  - Comando: obsutil $($obsArgs -join ' ')
  - Codigo de salida: $exitCode
  - Salida de obsutil:
$outputText

*** REQUIRE ATENCION MANUAL ***
"@
}

Write-Host "Resultado: $(if ($success) { 'EXITO' } else { 'FALLA' }) (exit $exitCode)"
Send-SmnNotification -Subject $subject -Message $body

# ── Fin ───────────────────────────────────────────────────────────────

exit $exitCode
