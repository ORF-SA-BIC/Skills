---
name: etl-git-vs-desplegado
description: Compara un proyecto SSIS desplegado (SSISDB de sqldatametricsdev o sqldatametrics) contra su repositorio Git de ANALITICA (ETLDev / ETL en git.orf.com.co), explica cada diferencia en palabras (tareas, flechas, SQL, quién desplegó y cuándo) y, con el visto bueno de Deimar, deja Git igual a lo desplegado y lo sube. Úsala cuando Deimar diga "Git vs. desplegado", "actualiza el git", "sube lo desplegado a git", "por qué sale distinto", "alinea el repo", o pegue una fila roja de la pantalla «Git vs. desplegado» del DataMetrics Cockpit.
---

# Git vs. desplegado (ETL SSIS)

El objetivo: que **Git, tu copia local y lo desplegado** digan lo mismo, y cuando no, saber **qué** cambió,
**quién** y **cuándo**, y **cuál** de los lados es el correcto. Nunca se despliega nada desde esta skill: solo se lee
el servidor y, con permiso, se sube a Git.

## Dónde está cada cosa

| Repo (copia local) | Remoto | Servidor que refleja |
|---|---|---|
| `C:\DEIMAR\ANALITICA\ETLDev` | `https://git.orf.com.co/ANALITICA/ETLDev` (rama `main`) | `sqldatametricsdev` (SSISDB) |
| `C:\DEIMAR\ANALITICA\ETL` | `https://git.orf.com.co/ANALITICA/ETL` (rama `main`) | `sqldatametrics` (PROD, SSISDB) |
| `Cubos`, `CubosDev`, `CubosTab`, `CubosDevTab` | mismo servidor de Git | cubos (no cubiertos por el script) |

Cada proyecto vive en `Bronze\<Proyecto>\` con **cuatro copias** del paquete — hay que dejarlas todas iguales:

- `Solucion_VS\<Paquete>\<Paquete>.dtsx` (+ `.dtproj`, `.database`, `Project.params`, `.sln`) ← **la que compara el cockpit**
- `Contenido_ISPAC\` (el .ispac descomprimido) · `Paquetes_DTSX\` (solo los .dtsx) · `<Proyecto>.ispac` · `LEAME_IMPORTACION.txt`

La pantalla del cockpit: `http://localhost:3090/git` → «Git vs. desplegado» (código en
`C:\DEIMAR\ARSYS\datametrics-cockpit`, `GitCompareService.cs`). Al abrir una fila muestra «Qué se comparó»: repo y rama,
archivo exacto, ruta de tu copia, servidor + `SSISDB\carpeta\proyecto`, versión, quién desplegó y el último commit.

## El método (en este orden)

### 1. Comparar — solo lectura

```powershell
& "$HOME\.claude\Automatizacion\Skills\.agents\personas\deimar\etl-git-vs-desplegado\alinear_git_con_desplegado.ps1" -Repo ETL -Proyecto DTSPresupuestoVentaBlancoEGV_BRONZE
```

Dice, por paquete: tareas/flechas que están solo en un lado, SQL que cambió, versión desplegada, **quién desplegó**
(sale de `catalog.operations` tipo 101 → `caller_name`; `catalog.projects.deployed_by_name` a veces dice la cuenta
del servicio, no la persona) y el último commit que tocó la carpeta.

Para ver el SQL completo de una tarea, extraerlo de los dos lados y hacer
`git diff --no-index --ignore-all-space` (ver «Ver el detalle» abajo).

### 2. Decidir cuál es el correcto — esto lo decide Deimar

Reglas que sirvieron:

- **Fechas**: si se desplegó DESPUÉS del último commit → casi siempre «se desplegó sin subir a Git» → lo correcto es
  lo desplegado. Si Git cambió DESPUÉS del despliegue → falta desplegar, **o** se importó a Git una exportación vieja
  (pasó el 25/11/2026: la «importación inicial» de las 14:41 subió versiones anteriores a despliegues de la mañana).
- **Qué hace la diferencia**: leerla. Ej.: la tarea «Fin» de ETL_PresupuestoEGV hacía `UPDATE Control_Ejecucion_Etl ...
  WHERE id = 37` y el id 37 no existía en DEV ni en PROD → era inútil → lo correcto era lo desplegado (sin «Fin»).
- **Comparar DEV y PROD**: si los dos servidores coinciden entre sí y solo Git es distinto, Git está atrás.
- Si hay una exportación a mano (p. ej. `C:\RespaldoETL\SQLDATAMETRICSDEV_<fecha>\Bronze\<Proyecto>`), **verificar que
  sea igual a lo desplegado** antes de usarla: el nombre de la carpeta trae la fecha del respaldo, pero los archivos
  pueden haberse reexportado después (mirar `LastWriteTime` y comparar tareas/SQL).

### 3. Preparar — copia a tu copia local, sin commit

```powershell
# desde lo desplegado:
... -Repo ETL -Proyecto CargarCarteraBlancoJQ_BRONZE -Fase Preparar
# o desde una exportación ya hecha:
... -Repo ETLDev -Proyecto ETL_PresupuestoEGV -Fase Preparar -Fuente C:\RespaldoETL\SQLDATAMETRICSDEV_20261120_105156\Bronze\ETL_PresupuestoEGV
```

El script se niega si tu copia está atrás de Git o ya tiene cambios en ese proyecto. Busca contraseñas en todos los
archivos **y dentro del .ispac** (el .ispac de `catalog.get_project` trae las contraseñas en claro — ProtectionLevel
ServerStorage); si encuentra alguna, revierte tu copia y no sigue. No copia `*.user` / `*.suo` / bin / obj / .vs.

Muestra el diff con `--ignore-cr-at-eol`: los .dtsx/.dtproj del repo están mezclados LF/CRLF y la exportación viene
en CRLF, así que **`git diff` a secas marca el archivo entero**; lo que cuenta es el diff sin finales de línea.
Ruido esperado en una reexportación: GUIDs del `.sln`, `design-time-name` y fecha del `.database`, el LEAME.

### 4. Subir — SOLO con el sí de Deimar en el chat

```powershell
... -Repo ETL -Proyecto CargarCarteraBlancoJQ_BRONZE -Fase Subir -Confirmo -Mensaje "fix: alinea CargarCarteraBlancoJQ_BRONZE con lo desplegado en SQLDATAMETRICS"
```

- Mensaje: Conventional Commits, tipo en inglés y descripción en español (`fix: ...`, `chore: ...`). En el cuerpo, el
  script pone servidor, versión, fecha y quién desplegó; si se usó `-Fuente`, la ruta. Si hay un porqué de negocio
  (como el id 37 inexistente), agregarlo a mano con `git commit --amend` **antes** del push, o escribir el commit a mano.
- Push normal a `main`. Nunca forzado. El autor es el `user.name` de la copia (Deimar).
- El sí para un proyecto no vale para el siguiente: confirmar cada uno.
- Después: en el cockpit «Traer de Git y comparar» (o `GET /api/git/<Repo>/compare?refresh=true`) → debe salir
  «Todo igual: Git, tu copia y lo desplegado».

## Falsos «distinto» conocidos (no son cambios)

| Lo que se ve | Qué es | Estado |
|---|---|---|
| `DTS:ProtectionLevel` 0 en Git, 5 desplegado; BOM al inicio en Git y no en el servidor | El catálogo guarda el paquete con ServerStorage | La huella del cockpit ya lo ignora |
| «cambió la conexión X (en Conexión.ConnectionString)» con la cadena idéntica | La lista global `DtsxFingerprint.ServerAliases` estaba vacía en la comparación Git y llena en otra pantalla; la caché mezclaba huellas | **Corregido el 26/11/2026** (la comparación llena los alias y la caché los incluye en la llave). Si reaparece: reiniciar la API y comparar de nuevo |
| «cambió la tarea «Tarea Script …»» sin cambios de código | Mismo código C# del Script Task, solo cambió el **orden** de los `ProjectItem` dentro del .dtsx | Pendiente en el cockpit; verificar comparando archivo por archivo (`ScriptMain.cs`, `AssemblyInfo.cs`, …) |

Regla: **antes de decir que algo cambió, verificar a mano** que la diferencia exista en el contenido (tareas, SQL,
código), no solo en la huella.

## Ver el detalle de una diferencia

```powershell
Add-Type -AssemblyName System.IO.Compression
$cn = New-Object System.Data.SqlClient.SqlConnection "Server=sqldatametrics;Database=SSISDB;Integrated Security=true"
$cn.Open(); $c = $cn.CreateCommand(); $c.CommandText = "EXEC catalog.get_project N'Bronze', N'<Proyecto>'"; $b = [byte[]]$c.ExecuteScalar(); $cn.Close()
$z = New-Object IO.Compression.ZipArchive((New-Object IO.MemoryStream(,$b)))
# leer la entrada .dtsx, sacar SqlStatementSource de la tarea, HtmlDecode dos veces, y compararlo con
# git -C C:\DEIMAR\ANALITICA\ETL show origin/main:Bronze/<Proyecto>/Solucion_VS/<Paquete>/<Paquete>.dtsx
```

Al mostrar SQL o cadenas de conexión, **tapar contraseñas** (`(password|pwd)=***`). No dejar .ispac ni .dtsx de PROD en
carpetas sueltas: borrarlos al terminar.

## Lo que esta skill NO hace

- No despliega a SSISDB (para eso: memoria `ssis-modificar-etl` y el visto bueno de Deimar; en PROD, siempre preguntar).
- No compara cubos con el script (el cockpit sí lo hace: `.xmla` / `Model.bim` contra el servidor).
- No sube a Git sin el sí explícito de Deimar.

## Historial

- 26/11/2026: creada. Casos: ETL_PresupuestoEGV (ETLDev, commit `90c707a`, quitó «Fin»); HSEQ ×2 y ResultadoRuta
  (falsos «distinto» por alias → corregido en el cockpit); pendientes en `ETL` (PROD): CargarCarteraBlancoJQ_BRONZE
  (índice columnar del plan de mejora, v103) y DTSPresupuestoVentaBlancoEGV_BRONZE (corrección de duplicados por la
  llave de 4 columnas, v102).
