# OBS Browser+ Watchdog — Configuración productiva

El script sincroniza (`obsutil sync`) la carpeta de trabajo a un bucket de Huawei Cloud OBS **diariamente** y **notifica por SMN** **solo si OBS Browser+ está caído**. Una sola tarea `obsbplus-sync`.

---

## Piezas

| Pieza | Rol |
|---|---|
| `obsbplus_watchdog.ps1.ps1` | Hace el sync (siempre) + SMN si OBS Browser+ caído. |
| Tarea **`obsbplus-sync`** | Ejecuta el script diario (defecto 22:30), sesión cerrada. Única tarea. |
| `.env` | Credenciales + config (no al repo). |
| `.obsutilconfig` | Config obsutil; en `%USERPROFILE%` del usuario de la tarea. |
| Topic SMN | Suscripciones (destinatarios) en consola Huawei Cloud. |

## Requisitos

- Windows + **PowerShell 5.1+**, `obsutil` en ruta estable.
- **IAM user** con permiso **lectura/escritura** en el bucket; **topic SMN** con suscripciones **confirmadas**.
- **Cuenta de Windows con contraseña real** (el PIN no sirve para `/RU /RP`).

## Estructura

Script y `.env` **en la misma carpeta**:
```
C:\ops\obsbplus\
├── obsbplus_watchdog.ps1.ps1
└── .env
```

## `.env`

```ini
HWCLOUD_ACCESS_KEY=...
HWCLOUD_SECRET_KEY=...
HWCLOUD_PROJECT_ID=...
HWCLOUD_SMN_TOPIC_URN=urn:smn:la-north-2:<project_id>:monitor
OBSUTIL_SCHEDULE=DAILY            # DAILY u ONCE
OBSUTIL_START_TIME=22:30          # HH:mm
OBSUTIL_RUN_USER=DOMINIO\usuario  # ej: CHINA\n00928143
OBSUTIL_RUN_PASSWORD=<password Windows>
```
> ⚠️ Secretos en texto plano: restringe NTFS y no subas al repo.

## Parámetros del script a ajustar en producción

| Parámetro | Ajustar a |
|---|---|
| `$ObsUtilPath` | Ruta real del `obsutil.exe`. |
| `$ObsUtilArgs` | `sync <origen> obs://<bucket>` (bucket sin dominio; **sin `-r`**). |
| `$HwCloudRegion` / `$ObsUtilEndpoint` | Región SMN / endpoint OBS. |
| `$ProcessName` | Proceso a monitorear (default `obs-browser-plus`). |

> ⚠️ Bucket = `obs://<bucket>` **sin dominio**; `sync` **no admite `-r`** (siempre recursivo).
> `$LogFile` default = `$env:USERPROFILE\Documents\obsbplus_watchdog.log`. `$ObsUtilTaskName` default = `obsbplus-sync`. Schedule/hora/usuario del `.env`.

## obsutil (auto-configurado)

El script escribe `%USERPROFILE%\.obsutilconfig` (UTF-8 sin BOM; obsutil cifra AK/SK al leer). Debe ser el **mismo usuario** que corre la tarea. `sync` con `force=true` → seguro headless.

Validar (opcional):
```powershell
& "C:\ruta\obsutil.exe" sync <origen> obs://<bucket> -dryRun
& "C:\ruta\obsutil.exe" ls -s
```

## Crear la tarea

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\obsbplus_watchdog.ps1.ps1 -CreateTask
```
Crea `obsbplus-sync` (no sincroniza en esa corrida): `/SC DAILY /ST 22:30` + `/RU /RP` (sesión cerrada). Si ya existe con otra hora, la **ajusta sola**.

**Modo operación** (sin `-CreateTask`, al correr la tarea o a mano):
1. Comprueba OBS Browser+. **Siempre** ejecuta el sync.
2. **Solo si está caído** → SMN con el resultado real (EXITO si exit 0, FALLA si no).
3. `exit 0/1` según el sync.

Notas: el sync es **inline** (no `/Run` de otra tarea); mientras sube la tarea queda `Running` (la próxima corrida se omite si aún corre). 1ª vez sube todo (~GB); luego incremental. Manual = script sin `-CreateTask`.

## Consola Huawei Cloud (una vez)

### SMN — topic + suscripciones
1. SMN → **Create Topic** (`monitor`, región = `HWCLOUD_REGION`).
2. **Add Subscription** (Email/SMS); destinatario **confirma** (correo). Estado `Confirmed`.
3. Copia el **Topic URN** → `.env`.

### IAM — user + permisos
1. IAM → **Create User** con **Programmatic access** → **AK/SK** (SK se ve 1 vez); anota el **Project ID**.
2. Asigna `OBS OperateAccess` + `SMN` (o policy mínima):

```json
{
  "Version": "1.1",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["obs:bucket:ListBucket","obs:object:GetObject","obs:object:PutObject","obs:object:DeleteObject","obs:bucket:ListBucketMultipartUploads","obs:object:AbortMultipartUpload"],
    "Resource": ["obs:*:*:bucket:<bucket>","obs:*:*:object:<bucket>/*"]
  }]
}
```

### OBS — bucket
OBS → **Create Bucket** (misma región que `OBSUTIL_ENDPOINT`; name = el de `$ObsUtilArgs`).

## Verificación

```powershell
schtasks /Query /V /TN obsbplus-sync | findstr /R "Schedule Start Next Logon Run"
```
Confirmar `Daily`, `Logon Mode: Interactive/Background`, `Next Run Time` poblado.

```powershell
& "C:\ruta\obsutil.exe" sync <origen> obs://<bucket> -dryRun   # exit 0
```
Con el proceso caído, llega correo `[OBS Watchdog] EXITO/FALLA - ...`. Si está corriendo → sync sin correo.

## Troubleshooting

`Last Result` de la tarea:

| Código | Significado | Acción |
|---|---|---|
| `0` | Éxito | — |
| `267009`/`267011` | Corriendo | Esperar |
| `3` | Flag inválido (ej. `-r`) | Quitar el flag |
| `0xC000013A` | Abortada (Ctrl+C) | No es error de config |
| `0x41303` | Credenciales inválidas | Recrear con `/RP` |

- **SMN no llega**: suscripciones `Confirmed`; log `SMN HTTP 200`; región/project ok (solo se notifica con OBS Browser+ caído).
- **NoSuchBucket/403**: bucket sin dominio; IAM con permisos; `.obsutilconfig` sin BOM.
- **Tarea siempre `Running`**: sync largo; la próxima se omite. Si está colgado, `schtasks /End /TN obsbplus-sync`.

## Pasos del usuario

1. **Desplegar** script + `.env` juntos (ej. `C:\ops\obsbplus\`).
2. **Llenar el `.env`** (ver arriba).
3. **Ajustar defaults del script**: `$ObsUtilPath`, `$ObsUtilArgs`, `$HwCloudRegion`, `$ObsUtilEndpoint`, `$ProcessName`.
4. **Consola Huawei Cloud** (una vez): topic SMN + suscripciones confirmadas; IAM user con AK/SK + permisos; bucket.
5. **Crear la tarea**:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\obsbplus_watchdog.ps1.ps1 -CreateTask
   ```
6. **Verificar** (ver sección Verificación).
7. **Probar**: `obsutil sync ... -dryRun` (exit 0); opcional correr el script sin `-CreateTask` con OBS Browser+ caído → correo SMN.

### Mantenimiento
- **Cambió la contraseña** → `schtasks /Change /TN obsbplus-sync /RU "DOMINIO\usuario" /RP "<nueva>"` (o `OBSUTIL_RUN_PASSWORD` en `.env` + `-CreateTask`).
- **Cambiar hora** → `OBSUTIL_START_TIME` en `.env` + `-CreateTask`.
- **Sync a mano** → script sin `-CreateTask`.