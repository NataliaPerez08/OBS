# obsutil-sync — Sincronizacion de carpeta con obsutil (solo obsutil)

Script que **sincroniza una carpeta local hacia un bucket OBS** de Huawei Cloud
usando **unicamente `obsutil`** (`obsutil sync`). Al final **notifica via SMN**
(correo/SMS) si la sincronizacion fue **exitosa** o **fallo**.

A diferencia del watchdog (`obsbplus_watchdog.ps1`), este script **NO crea
ninguna tarea programada**: la tarea la crea el usuario (ver seccion 3).

---

## 1. Estructura

```
obsutil-sync/
├── obsutil_sync.ps1      (script)
├── .env                  (credenciales + config; NO va al repo)
└── .env.example          (plantilla)
```

El script lee el `.env` que esta junto a el y ademas configura `obsutil`
(AK/SK/endpoint) escribiendo `%USERPROFILE%\.obsutilconfig` si no existe.

## 2. Configuracion del `.env`

```ini
HWCLOUD_ACCESS_KEY=AccessKey
HWCLOUD_SECRET_KEY=SecretKey
HWCLOUD_PROJECT_ID=ProjectId
HWCLOUD_SMN_TOPIC_URN=urn:smn:la-north-2:<project_id>:monitor
OBSUTIL_SYNC_SOURCE=C:\ruta\a\la\carpeta
OBSUTIL_SYNC_BUCKET=temporal-firmware
```

| Variable | Descripcion |
|---|---|
| `HWCLOUD_ACCESS_KEY` / `HWCLOUD_SECRET_KEY` / `HWCLOUD_PROJECT_ID` | Credenciales IAM (OBS + SMN). |
| `HWCLOUD_SMN_TOPIC_URN` | URN del topic SMN (destinatarios en la consola). |
| `OBSUTIL_SYNC_SOURCE` | Carpeta local a sincronizar (origen). |
| `OBSUTIL_SYNC_BUCKET` | Bucket destino, **sin dominio** (`obs://<bucket>`). |

Tambien puedes pasar la configuracion por parametros (ver seccion 5).

## 3. Creacion de la tarea programada (por el usuario)

Este script **no crea la tarea**. El usuario la crea una sola vez, por ejemplo
con `schtasks` (sesion cerrada, `/RU` + `/RP`):

```powershell
schtasks /Create /TN "obsutil-sync" `
  /TR "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"C:\ops\obsutil-sync\obsutil_sync.ps1`"" `
  /SC DAILY /ST 22:30 `
  /RU "DOMINIO\usuario" `
  /RP "password_de_windows" `
  /F
```

Tambien se puede crear desde el **Planificador de tareas** de Windows
(Task Scheduler): la accion es ejecutar `powershell.exe` con los argumentos
`-NoProfile -ExecutionPolicy Bypass -File "C:\ops\obsutil-sync\obsutil_sync.ps1"`.

> La tarea debe correr con el **mismo usuario** cuyo `.obsutilconfig` se creo
> (o dejarla crear el archivo en su primera ejecucion).

## 4. Ejecucion

Ejecucion manual (ruta completa):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "D:\Documentos-D\Handover-Natalia\ProyectosActivos\Partners\TELMEX\Angeles\OBS\obsutil-sync\obsutil_sync.ps1"
```

Para probar sin subir nada (dry-run) y sin notificar:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "D:\Documentos-D\Handover-Natalia\ProyectosActivos\Partners\TELMEX\Angeles\OBS\obsutil-sync\obsutil_sync.ps1" -DryRun -NoNotify
```

Desde la propia carpeta del script tambien sirve:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\obsutil_sync.ps1
```

Al terminar notifica:

- `[OBS Sync] EXITO - Sync completado en <HOST>` → exit `0`
- `[OBS Sync] FALLA - Sync con error en <HOST>` → exit distinto de `0`

## 5. Parametros

| Parametro | Descripcion | Default |
|---|---|---|
| `-ObsUtilPath` | Ruta al `obsutil.exe`. | (ver cabecera del script) |
| `-SourceDir` | Carpeta origen (override de `OBSUTIL_SYNC_SOURCE`). | — |
| `-Bucket` | Bucket destino (override de `OBSUTIL_SYNC_BUCKET`). | — |
| `-LogFile` | Ruta del log. | `C:\Users\Administrator\Documents\obsutil_sync.log` |
| `-DryRun` | Solo simula el sync. | off |
| `-NoNotify` | Omite la notificacion SMN. | off |
| `-HwCloudRegion` / `-HwCloudEndpoint` | Region / endpoint del SMN. | `la-north-2` |
| `-AccessKey` / `-SecretKey` / `-ProjectId` / `-TopicUrn` | Credenciales SMN (override del `.env`). | — |

## 6. Verificacion

```powershell
schtasks /Query /V /TN obsutil-sync /FO LIST | findstr /R "Schedule Start Next Logon Run As Status Last"
```

Revisar el log despues de cada corrida:

```powershell
Get-Content C:\Users\<usuario>\Documents\obsutil_sync.log -Tail 10
```

> La primera corrida sube **todo**; las siguientes son **incrementales**
> (solo cambios).
