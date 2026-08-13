# C:\ops\obsbplus_watchdog.ps1.ps1
# Objetivo: Sincronizar (obsutil sync) la carpeta de trabajo hacia un bucket
#           de Huawei Cloud OBS de forma diaria, y notificar via Huawei Cloud
#           SMN (Simple Message Notification) SOLO si OBS Browser+ no esta
#           activo (incluye el nombre del host).
#
# Diseño: UNA sola tarea programada 'obsbplus-sync' ejecuta este script
#           diariamente (por defecto 22:30), con sesion cerrada (/RU+/RP).
#           El script siempre sincroniza; si ademas detecta OBS Browser+
#           caido, publica una notificacion SMN con el resultado real del sync.
#
# Setup: correr una vez con -CreateTask para crear/ajustar la tarea (no sincroniza
#           en esa corrida). Configuracion via .env (OBSUTIL_* / HWCLOUD_*).
#
# NOTA: los destinatarios (correo/SMS) se configuran en la consola de
#       Huawei Cloud como SUSCRIPCIONES del topic SMN (no se definen aqui).

param(
  [string]$ProcessName      = "obs-browser-plus",
  [string]$ObsUtilTaskName  = "obsbplus-sync",                     # Nombre de la unica tarea programada (ejecuta este script)
  [string]$LogFile          = "$env:USERPROFILE\Documents\obsbplus_watchdog.log",
  [string]$HwCloudRegion    = "la-north-2",                       # Region donde esta el topic SMN (ej: cn-north-4, la-north-2)
  [string]$HwCloudEndpoint  = "",                                 # Opcional. Si se omite se usa https://smn.<region>.myhuaweicloud.com
  [string]$AccessKey        = "",                                 # AK de Huawei Cloud (si vacio se toma de HWCLOUD_ACCESS_KEY)
  [string]$SecretKey        = "",                                 # SK de Huawei Cloud (si vacio se toma de HWCLOUD_SECRET_KEY)
  [string]$ProjectId        = "",                                 # Project ID (si vacio se toma de HWCLOUD_PROJECT_ID)
  [string]$TopicUrn         = "",                                 # URN del topic SMN (si vacio se toma de HWCLOUD_SMN_TOPIC_URN)
  [string]$ObsUtilPath      = "C:\Users\n00928143\Downloads\obsutil_windows_amd64\obsutil_windows_amd64_5.8.3\obsutil.exe", # Ruta al ejecutable obsutil
  [string]$ObsUtilArgs      = "sync C:\Users\n00928143\Downloads\ obs://temporal-firmware", # Comando obsutil (argumentos); bucket como obs://<bucket> (sin dominio, sin -r: sync es recursivo por defecto)
  [string]$ObsUtilEndpoint  = "obs.la-north-2.myhuaweicloud.com", # Endpoint OBS usado para configurar obsutil
  [string]$ObsUtilSchedule     = "",                               # Tipo de planificacion (DAILY u ONCE); si vacio se toma de OBSUTIL_SCHEDULE
  [string]$ObsUtilStartTime    = "",                               # Hora de inicio HH:mm (ej: 22:30); si vacio se toma de OBSUTIL_START_TIME
  [string]$ObsUtilRunUser      = "",                               # Usuario con el que corre la tarea (ej: CHINA\n00928143); si vacio se toma de OBSUTIL_RUN_USER
  [string]$ObsUtilRunPassword  = "",                               # Contrasena del usuario (correr con sesion cerrada); si vacio se toma de OBSUTIL_RUN_PASSWORD
  [switch]$CreateTask                                             # Crear la tarea sin preguntar (ejecucion sin consola)
)

# ── Cargar .env (junto al script) si las variables no estan definidas ───
# Permite que el script funcione desde una tarea programada (sin entorno).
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

# ── Resolver credenciales/config (parametro > env > defaults) ──────────

if (-not $AccessKey) { $AccessKey = $env:HWCLOUD_ACCESS_KEY }
if (-not $SecretKey) { $SecretKey = $env:HWCLOUD_SECRET_KEY }
if (-not $ProjectId) { $ProjectId = $env:HWCLOUD_PROJECT_ID }
if (-not $TopicUrn)  { $TopicUrn  = $env:HWCLOUD_SMN_TOPIC_URN }

if (-not $ObsUtilSchedule)   { $ObsUtilSchedule   = $env:OBSUTIL_SCHEDULE }
if (-not $ObsUtilStartTime)  { $ObsUtilStartTime  = $env:OBSUTIL_START_TIME }
if (-not $ObsUtilRunUser)    { $ObsUtilRunUser    = $env:OBSUTIL_RUN_USER }
if (-not $ObsUtilRunPassword){ $ObsUtilRunPassword= $env:OBSUTIL_RUN_PASSWORD }

# Defaults finales (solo si siguen vacios tras params + .env)
if (-not $ObsUtilSchedule)  { $ObsUtilSchedule  = "DAILY" }
if (-not $ObsUtilStartTime) { $ObsUtilStartTime = "22:30" }
if (-not $ObsUtilRunUser)   { $ObsUtilRunUser   = "CHINA\n00928143" }

# ── Funciones auxiliares ──────────────────────────────────────────────

function Write-Log($msg) {
  $ts = (Get-Date).ToString("s")
  "$ts | $msg" | Out-File -Append $LogFile -Encoding UTF8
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

# Canonical URI segun el SDK de Huawei Cloud (firma V3):
# se codifica cada segmento del path y se garantiza un '/' final.
function Get-HwCanonicalUri {
  param([string]$Path)
  $encoded = ($Path.Split("/") | ForEach-Object { [System.Uri]::EscapeDataString($_) }) -join "/"
  if (-not $encoded.EndsWith("/")) { $encoded += "/" }
  return $encoded
}

# Comprueba si la tarea programada existe.
function Test-ScheduledTaskExists {
  param([string]$Name)
  $null = schtasks /Query /TN $Name 2>&1 | Out-String
  return ($LASTEXITCODE -eq 0)
}

# Configura obsutil (AK/SK/endpoint) escribiendo directamente el archivo
# .obsutilconfig (UTF-8 sin BOM, AK/SK en texto plano: obsutil los cifra
# automaticamente al leer). NOTA: 'obsutil config -i= -k= -e=' NO funciona
# en la nube publica (esos flags solo se registran en HEC), por eso se
# escribe el archivo directamente.
function Initialize-ObsUtil {
  $configFile = Join-Path $env:USERPROFILE ".obsutilconfig"

  if (-not $AccessKey -or -not $SecretKey) {
    Write-Log "ERROR | No hay AccessKey/SecretKey para configurar obsutil."
    return $false
  }
  if (-not (Test-Path -LiteralPath $ObsUtilPath)) {
    Write-Log "ERROR | No se encuentra obsutil: $ObsUtilPath"
    return $false
  }

  $valid = $false
  if (Test-Path -LiteralPath $configFile) {
    try {
      $cfgContent = Get-Content -LiteralPath $configFile -Raw
      $ep    = [regex]::Match($cfgContent, "(?m)^\s*endpoint\s*=\s*(\S+)\s*$").Groups[1].Value
      $akVal = [regex]::Match($cfgContent, "(?m)^\s*ak\s*=\s*(\S*)\s*$").Groups[1].Value
      $skVal = [regex]::Match($cfgContent, "(?m)^\s*sk\s*=\s*(\S*)\s*$").Groups[1].Value
      $valid = ($ep -and $ep -ne "http://your-endpoint" -and
                $akVal -and $akVal -notmatch "\*" -and
                $skVal -and $skVal -notmatch "\*")
    } catch {
      $valid = $false
    }
    if ($valid) {
      Write-Log "INFO | obsutil ya estaba configurado."
      return $true
    }
    Write-Log "WARN | obsutil con configuracion incompleta o invalida; reconfigurando..."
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
    return $true
  } catch {
    Write-Log "ERROR | No se pudo escribir la configuracion de obsutil: $($_.Exception.Message)"
    return $false
  }
}

# Crea la tarea programada que ejecuta ESTE script (modo operacion: sync + SMN).
# /TR ejecuta el propio script con -LogFile; /SC + /ST planifica; /RU + /RP
# para que la tarea corra aunque la sesion este cerrada.
function New-ObsUtilScheduledTask {
  param([string]$Name)
  $scriptPath = $PSCommandPath
  $runCmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`" -LogFile `"$LogFile`""
  $schArgs = @("/Create", "/TN", $Name, "/TR", $runCmd, "/SC", $ObsUtilSchedule, "/ST", $ObsUtilStartTime, "/F")
  if ($ObsUtilRunUser -and $ObsUtilRunPassword) {
    $schArgs += @("/RU", $ObsUtilRunUser, "/RP", $ObsUtilRunPassword)
  }
  try {
    $createResult = & schtasks $schArgs 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0 -and $createResult -match "SUCCESS|correctamente") {
      Write-Log "INFO | Tarea '$Name' creada. Comando: $runCmd | Planificacion: $ObsUtilSchedule $ObsUtilStartTime | RunAs: $(if ($ObsUtilRunUser) { $ObsUtilRunUser } else { 'usuario interactivo' })"
      return $true
    }
    Write-Log "ERROR | schtasks /Create fallo: $($createResult.Trim())"
    return $false
  } catch {
    Write-Log "ERROR | Excepcion creando tarea '$Name': $($_.Exception.Message)"
    return $false
  }
}

# Devuelve la hora de inicio (Start Time) de la tarea, o $null si no existe.
function Get-ScheduledTaskStartTime {
  param([string]$Name)
  try {
    $q = schtasks /Query /TN $Name /V /FO LIST 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { return $null }
    $line = ($q -split "`r?`n" | Where-Object { $_ -match "^\s*Start Time:\s*(.+)$" } | Select-Object -First 1)
    if (-not $line) { return $null }
    $val = ($line -replace "^\s*Start Time:\s*", "").Trim()
    return $val
  } catch { return $null }
}

# Si la tarea existe y su hora difiere de la configurada, la actualiza.
function Sync-ScheduledTaskStartTime {
  param([string]$Name, [string]$ExpectedTime)
  if (-not $ExpectedTime) { return $false }
  $current = Get-ScheduledTaskStartTime -Name $Name
  if (-not $current) { return $false }
  # Normalizar formato (schtasks reporting puede devolver 12:00:00 AM o 22:30)
  try {
    $currentNorm = ([DateTime]$current).ToString("HH:mm")
  } catch { $currentNorm = $current }
  $expectedNorm = $ExpectedTime
  if ($currentNorm -eq $expectedNorm) { return $false }
  try {
    $r = schtasks /Change /TN $Name /ST $ExpectedTime 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0 -and $r -match "SUCCESS|correctamente") {
      Write-Log "INFO | Hora de tarea '$Name' actualizada a $ExpectedTime (antes: $currentNorm)."
      return $true
    }
    Write-Log "WARN | No se pudo cambiar la hora de '$Name' a $($ExpectedTime): $($r.Trim())"
    return $false
  } catch {
    Write-Log "WARN | Excepcion cambiando hora de '$Name': $($_.Exception.Message)"
    return $false
  }
}

# Publica una notificacion en el topic SMN usando la API
# POST /v2/{project_id}/notifications/topics/{topic_urn}/publish
# Autenticacion: firma SDK-HMAC-SHA256 (Signature V3).
function Send-SmnNotification {
  param([string]$Subject, [string]$Message)

  if (-not $AccessKey -or -not $SecretKey -or -not $ProjectId -or -not $TopicUrn) {
    Write-Log "ERROR | SMN: Faltan credenciales/configuracion (AccessKey, SecretKey, ProjectId, TopicUrn)."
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

    # Paso 1: CanonicalRequest
    $payloadHash = Get-Sha256Hex ([System.Text.Encoding]::UTF8.GetBytes($payload))
    $canonicalRequest = "POST`n$canonicalUri`n`n$canonicalHeaders`n$signedHeaders`n$payloadHash"

    # Paso 2: StringToSign
    $hashedCanonicalRequest = Get-Sha256Hex ([System.Text.Encoding]::UTF8.GetBytes($canonicalRequest))
    $stringToSign = "SDK-HMAC-SHA256`n$sdkDate`n$hashedCanonicalRequest"

    # Paso 3: Signature = HexEncode(HMAC-SHA256(SK, StringToSign))
    $signature = Get-HmacSha256Hex -Key $SecretKey -Text $stringToSign

    # Paso 4: Authorization header
    $authorization = "SDK-HMAC-SHA256 Access=$AccessKey, SignedHeaders=$signedHeaders, Signature=$signature"

    # Enviar la peticion (HttpWebRequest sincrono: permite fijar el header Host)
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

$HostName = $env:COMPUTERNAME
$TimeStamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")

# ── 1) Estado de OBS Browser+ (solo decide si se notifica) ───────────

$procActive = [bool](Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
if ($procActive) {
  Write-Log "OK | Proceso '$ProcessName' corriendo en $HostName. El sync igualmente se ejecutara (sin notificacion)."
} else {
  Write-Log "WARN | Proceso '$ProcessName' NO esta corriendo en $HostName. Se ejecutara sync y se notificara."
}

# ── 2) Asegurar/crear la tarea programada ────────────────────────────

# Modo setup (-CreateTask): crea o ajusta la tarea y sale SIN sincronizar.
if ($CreateTask) {
  if (Test-ScheduledTaskExists -Name $ObsUtilTaskName) {
    Sync-ScheduledTaskStartTime -Name $ObsUtilTaskName -ExpectedTime $ObsUtilStartTime | Out-Null
    Write-Log "INFO | Setup: tarea '$ObsUtilTaskName' ya existe; hora sincronizada a $ObsUtilStartTime."
  } else {
    if (New-ObsUtilScheduledTask -Name $ObsUtilTaskName) {
      Write-Log "INFO | Setup completado: tarea '$ObsUtilTaskName' creada."
    }
  }
  exit 0
}

# Modo operacion (sin -CreateTask): si la tarea no existe, pedir autorizacion.
if (-not (Test-ScheduledTaskExists -Name $ObsUtilTaskName)) {
  $shouldCreate = $false
  try {
    $answer = Read-Host "La tarea '$ObsUtilTaskName' no existe. Desea crearla? [S/N]"
    $shouldCreate = ($answer -match "^\s*[sS]")
  } catch { $shouldCreate = $false }
  if ($shouldCreate) {
    New-ObsUtilScheduledTask -Name $ObsUtilTaskName | Out-Null
  } else {
    Write-Log "WARN | Tarea '$ObsUtilTaskName' no existe y no se autorizo su creacion. El sync igualmente se ejecutara."
  }
} else {
  Sync-ScheduledTaskStartTime -Name $ObsUtilTaskName -ExpectedTime $ObsUtilStartTime | Out-Null
}

# ── 3) Configurar obsutil (AK/SK/endpoint) ───────────────────────────

$obsConfigOk = Initialize-ObsUtil

# ── 4) Ejecutar el sync inline (siempre) ─────────────────────────────

$syncExit = -1
if (-not $obsConfigOk) {
  Write-Log "ERROR | Config obsutil invalida; no se ejecuta el sync."
} elseif (-not (Test-Path -LiteralPath $ObsUtilPath)) {
  Write-Log "ERROR | No se encuentra obsutil: $ObsUtilPath"
} else {
  try {
    Write-Log "INFO | Iniciando sync: $ObsUtilPath $ObsUtilArgs"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ObsUtilPath
    $psi.Arguments = $ObsUtilArgs
    $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.WaitForExit()
    $syncExit = $p.ExitCode
    $p.Close()
    Write-Log "INFO | Sync finalizado. Exit code: $syncExit"
  } catch {
    Write-Log "ERROR | Excepcion ejecutando sync: $($_.Exception.Message)"
    $syncExit = -1
  }
}

$syncSuccess = ($syncExit -eq 0)

# ── 5) Notificacion SMN (SOLO si OBS Browser+ estaba caido) ──────────

if (-not $procActive) {
  if ($syncSuccess) {
    $subject = "[OBS Watchdog] EXITO - Sync completado en $HostName"
    $body    = @"
Host: $HostName
Fecha/Hora: $TimeStamp

El proceso '$ProcessName' no estaba activo.
El sync obsutil se ejecuto y termino correctamente (exit 0).

Detalle:
  - Proceso monitoreado: $ProcessName
  - Tarea: $ObsUtilTaskName
  - Comando: $ObsUtilPath $ObsUtilArgs
  - Sync exit code: $syncExit
"@
  } else {
    $subject = "[OBS Watchdog] FALLA - Fallo sync en $HostName"
    $body    = @"
Host: $HostName
Fecha/Hora: $TimeStamp

El proceso '$ProcessName' no estaba activo.
Fallo el sync obsutil (exit code $syncExit).

Detalle del error:
  - Proceso monitoreado: $ProcessName
  - Tarea: $ObsUtilTaskName
  - Comando: $ObsUtilPath $ObsUtilArgs
  - Sync exit code: $syncExit

*** REQUIERE ATENCION MANUAL ***
"@
  }
  Send-SmnNotification -Subject $subject -Message $body
}

# ── Fin ───────────────────────────────────────────────────────────────

if ($syncSuccess) { exit 0 } else { exit 1 }
