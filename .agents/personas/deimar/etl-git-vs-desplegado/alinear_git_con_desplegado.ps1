<#
.SYNOPSIS
  Compara un proyecto SSIS desplegado (SSISDB) contra el repositorio Git de ANALITICA y, si se pide, deja el repositorio
  igual a lo desplegado y lo sube. Proceso validado el 26/11/2026 con ETL_PresupuestoEGV (ETLDev).

.DESCRIPTION
  Fases (parámetro -Fase):
    Comparar  (por defecto) Solo lee. Dice qué tareas, flechas y SQL difieren entre Git y lo desplegado, quién desplegó y
              cuándo, y cuál fue el último commit. No toca nada.
    Preparar  Copia a tu copia local del repositorio lo desplegado (o la exportación de -Fuente), revisa contraseñas y
              muestra el diff real (sin finales de línea). No hace commit.
    Subir     Hace Preparar + commit + push a main. Exige -Mensaje y -Confirmo. Nunca push forzado.

  Repositorios (C:\DEIMAR\ANALITICA):  ETLDev = sqldatametricsdev  ·  ETL = sqldatametrics
  Estructura de cada proyecto en el repo:  Bronze\<Proyecto>\
      Solucion_VS\<Paquete>\*.dtsx|.dtproj|.database|Project.params, Solucion_VS\<Paquete>.sln
      Contenido_ISPAC\  (foto del .ispac descomprimido)   Paquetes_DTSX\  (solo los .dtsx)
      <Proyecto>.ispac  LEAME_IMPORTACION.txt

.PARAMETER Fuente
  Opcional. Carpeta de una exportación ya hecha (p. ej. C:\RespaldoETL\SQLDATAMETRICSDEV_<fecha>\Bronze\<Proyecto>):
  se copia tal cual (sin *.user). Si no se da, se arma desde lo desplegado: .ispac, Contenido_ISPAC, Paquetes_DTSX y los
  .dtsx de Solucion_VS (con el ProtectionLevel que ya tenía el repo y sin valores sensibles).

.EXAMPLE
  .\alinear_git_con_desplegado.ps1 -Repo ETL -Proyecto DTSPresupuestoVentaBlancoEGV_BRONZE
.EXAMPLE
  .\alinear_git_con_desplegado.ps1 -Repo ETLDev -Proyecto ETL_PresupuestoEGV -Fase Preparar -Fuente C:\RespaldoETL\SQLDATAMETRICSDEV_20261120_105156\Bronze\ETL_PresupuestoEGV
.EXAMPLE
  .\alinear_git_con_desplegado.ps1 -Repo ETL -Proyecto CargarCarteraBlancoJQ_BRONZE -Fase Subir -Confirmo `
      -Mensaje "fix: alinea CargarCarteraBlancoJQ_BRONZE con lo desplegado en SQLDATAMETRICS"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('ETL', 'ETLDev')][string]$Repo,
    [Parameter(Mandatory)][string]$Proyecto,
    [string]$Carpeta = 'Bronze',
    [ValidateSet('Comparar', 'Preparar', 'Subir')][string]$Fase = 'Comparar',
    [string]$Fuente,
    [string]$Mensaje,
    [switch]$Confirmo,
    [string]$RaizRepos = 'C:\DEIMAR\ANALITICA'
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$servidor = @{ ETL = 'sqldatametrics'; ETLDev = 'sqldatametricsdev' }[$Repo]
$repoPath = Join-Path $RaizRepos $Repo
$projRel = "$Carpeta/$Proyecto"
$projPath = Join-Path $repoPath ($projRel -replace '/', '\')
if (-not (Test-Path (Join-Path $repoPath '.git'))) { throw "No existe el clon $repoPath. Clónalo primero (scripts\clonar-analitica.ps1 del cockpit)." }

function Invoke-Git {
    # git escribe avisos normales en stderr (p. ej. «To https://…» en el push); PowerShell 5.1 con Stop los toma como error.
    # Se juzga solo por el código de salida.
    param([string[]]$GitArgs)
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & git -C $repoPath @GitArgs 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $prev }
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') falló: $out" }
    $out
}
function Hide-Secret([string]$t) { $t -replace '(?i)(password|pwd)\s*=[^;"&<]*', '$1=***' }

# ---------------- 1. Lo desplegado ----------------
$cn = New-Object System.Data.SqlClient.SqlConnection "Server=$servidor;Database=SSISDB;Integrated Security=true;Application Name=skill-etl-git-vs-desplegado"
$cn.Open()
try {
    $cmd = $cn.CreateCommand()
    $cmd.CommandText = @"
SELECT p.object_version_lsn, CONVERT(varchar(16), SWITCHOFFSET(p.last_deployed_time, DATEPART(TZOFFSET, SYSDATETIMEOFFSET())), 120),
       COALESCE((SELECT TOP 1 o.caller_name FROM catalog.operations o WHERE o.operation_type = 101 AND o.object_id = p.project_id ORDER BY o.operation_id DESC), p.deployed_by_name)
FROM catalog.projects p JOIN catalog.folders f ON f.folder_id = p.folder_id WHERE f.name = @f AND p.name = @p
"@
    [void]$cmd.Parameters.AddWithValue('@f', $Carpeta); [void]$cmd.Parameters.AddWithValue('@p', $Proyecto)
    $rd = $cmd.ExecuteReader()
    if (-not $rd.Read()) { throw "No está desplegado: $servidor SSISDB\$Carpeta\$Proyecto" }
    $dep = [pscustomobject]@{ Version = $rd[0]; Fecha = $rd[1]; Por = $rd[2] }; $rd.Close()
    $cmd.Parameters.Clear()
    $cmd.CommandText = "EXEC catalog.get_project @f, @p"
    [void]$cmd.Parameters.AddWithValue('@f', $Carpeta); [void]$cmd.Parameters.AddWithValue('@p', $Proyecto)
    $ispac = [byte[]]$cmd.ExecuteScalar()   # OJO: trae contraseñas en claro (ServerStorage). Nunca imprimirlo ni dejarlo suelto.
}
finally { $cn.Close() }

$zip = New-Object IO.Compression.ZipArchive((New-Object IO.MemoryStream(, $ispac)))
$depFiles = @{}
foreach ($e in $zip.Entries) { $ms = New-Object IO.MemoryStream; $s = $e.Open(); $s.CopyTo($ms); $s.Close(); $depFiles[[Uri]::UnescapeDataString($e.FullName)] = $ms.ToArray() }
$zip.Dispose()
$depPackages = $depFiles.Keys | Where-Object { $_ -like '*.dtsx' }

# ---------------- 2. Git (rama principal remota) ----------------
Invoke-Git @('fetch', '--prune', 'origin') | Out-Null
$main = (Invoke-Git @('symbolic-ref', '--short', 'refs/remotes/origin/HEAD') | Select-Object -First 1).Trim()
$gitList = Invoke-Git @('ls-tree', '-r', '--name-only', $main, '--', $projRel)
$lastCommit = (Invoke-Git @('log', '-1', '--format=%h|%an|%ad|%s', '--date=format:%d/%m/%Y %H:%M', $main, '--', $projRel)) -join ''

function Get-Elements([string]$x) {
    # Tareas/contenedores, flechas (con origen → destino) y el SQL de cada tarea.
    $r = [ordered]@{}
    foreach ($m in [regex]::Matches($x, '<DTS:Executable\b[^>]*?DTS:refId="([^"]+)"[^>]*?DTS:ObjectName="([^"]*)"')) { $r["tarea «$($m.Groups[2].Value)»"] = '' }
    foreach ($m in [regex]::Matches($x, '<DTS:PrecedenceConstraint\b([^>]*)>', 'Singleline')) {
        $a = $m.Groups[1].Value
        $n = [regex]::Match($a, 'DTS:ObjectName="([^"]*)"').Groups[1].Value
        $f = ([regex]::Match($a, 'DTS:From="([^"]*)"').Groups[1].Value -split '\\')[-1]
        $t = ([regex]::Match($a, 'DTS:To="([^"]*)"').Groups[1].Value -split '\\')[-1]
        $r["flecha «$n» ($f → $t)"] = ''
    }
    foreach ($m in [regex]::Matches($x, 'DTS:ObjectName="([^"]*)"(?:(?!</DTS:Executable>).)*?SqlStatementSource="([^"]*)"', 'Singleline')) {
        $sql = [Net.WebUtility]::HtmlDecode([Net.WebUtility]::HtmlDecode($m.Groups[2].Value)) -replace '\s+', ' '
        $r["SQL de «$($m.Groups[1].Value)»"] = $sql.Trim()
    }
    $r
}

Write-Host "== $Proyecto · $servidor SSISDB\$Carpeta\$Proyecto" -ForegroundColor Cyan
Write-Host "   Desplegado: versión $($dep.Version), $($dep.Fecha) por $($dep.Por)"
Write-Host "   Último commit en Git ($main): $lastCommit"
$hayDiferencias = $false
foreach ($pk in $depPackages) {
    $gitPath = $gitList | Where-Object { $_ -like "$projRel/Solucion_VS/*/$pk" } | Select-Object -First 1
    $depText = [Text.Encoding]::UTF8.GetString($depFiles[$pk]).TrimStart([char]0xFEFF)
    if (-not $gitPath) { Write-Host "   $pk : NO está en Git" -ForegroundColor Yellow; $hayDiferencias = $true; continue }
    $gitText = ((Invoke-Git @('show', "${main}:$gitPath")) -join "`n").TrimStart([char]0xFEFF)
    $g = Get-Elements $gitText; $d = Get-Elements $depText
    $lineas = @()
    foreach ($k in $g.Keys) { if (-not $d.Contains($k)) { $lineas += "   - $k está en Git y no en lo desplegado" } elseif ($g[$k] -ne $d[$k]) { $lineas += "   - cambió el $k" } }
    foreach ($k in $d.Keys) { if (-not $g.Contains($k)) { $lineas += "   - $k está en lo desplegado y no en Git" } }
    $pl = '   (solo ruido: ProtectionLevel ' + [regex]::Match($gitText, 'DTS:ProtectionLevel="(\d)"').Groups[1].Value + ' vs ' + [regex]::Match($depText, 'DTS:ProtectionLevel="(\d)"').Groups[1].Value + ', BOM, orden de archivos del script)'
    if ($lineas.Count -eq 0) { Write-Host "   $pk : igual en tareas, flechas y SQL $pl" -ForegroundColor Green }
    else { $hayDiferencias = $true; Write-Host "   $pk :" -ForegroundColor Yellow; $lineas | ForEach-Object { Write-Host (Hide-Secret $_) } }
}
if ($Fase -eq 'Comparar') {
    if ($hayDiferencias) { Write-Host "`nPara dejar Git igual a lo desplegado: -Fase Preparar (revisa) y luego -Fase Subir -Confirmo -Mensaje '...'." }
    return
}

# ---------------- 3. Preparar: copiar a tu copia local ----------------
$ahead, $behind = ((Invoke-Git @('rev-list', '--left-right', '--count', "HEAD...$main")) -join '') -split '\s+'
if ([int]$behind -gt 0) { throw "Tu copia está $behind commit(s) atrás de Git: haz pull antes." }
$sucio = Invoke-Git @('status', '--porcelain', '--', $projRel)
if ($sucio) { throw "Tu copia ya tiene cambios sin subir en $projRel. Súbelos o descártalos antes:`n$($sucio -join "`n")" }

if ($Fuente) {
    if (-not (Test-Path $Fuente)) { throw "No existe $Fuente" }
    Get-ChildItem $Fuente -Recurse -File | Where-Object { $_.Extension -notin '.user', '.suo' -and $_.FullName -notmatch '\\(bin|obj|\.vs)\\' } | ForEach-Object {
        $dest = Join-Path $projPath $_.FullName.Substring($Fuente.TrimEnd('\').Length + 1)
        New-Item -ItemType Directory -Force (Split-Path $dest) | Out-Null
        Copy-Item $_.FullName $dest -Force
    }
}
else {
    # Desde lo desplegado. El .ispac y Contenido_ISPAC van tal cual (si traen contraseñas, el paso 4 lo frena).
    [IO.File]::WriteAllBytes((Join-Path $projPath "$Proyecto.ispac"), $ispac)
    foreach ($k in $depFiles.Keys) {
        $dest = Join-Path $projPath ("Contenido_ISPAC\" + ($k -replace '/', '\'))
        New-Item -ItemType Directory -Force (Split-Path $dest) | Out-Null
        [IO.File]::WriteAllBytes($dest, $depFiles[$k])
    }
    foreach ($pk in $depPackages) {
        [IO.File]::WriteAllBytes((Join-Path $projPath "Paquetes_DTSX\$pk"), $depFiles[$pk])
        # Solucion_VS: mismo ProtectionLevel y BOM que ya tenía el repo (normalmente 0 = DontSaveSensitive) y sin valores sensibles.
        $target = Get-ChildItem (Join-Path $projPath 'Solucion_VS') -Recurse -Filter $pk -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $target) { Write-Warning "No encontré $pk en Solucion_VS: no lo toco (agrégalo a mano a la solución)."; continue }
        $old = [IO.File]::ReadAllBytes($target.FullName)
        $bom = $old.Length -ge 3 -and $old[0] -eq 0xEF -and $old[1] -eq 0xBB -and $old[2] -eq 0xBF
        $level = [regex]::Match([Text.Encoding]::UTF8.GetString($old), 'DTS:ProtectionLevel="(\d)"').Groups[1].Value
        $text = [Text.Encoding]::UTF8.GetString($depFiles[$pk]).TrimStart([char]0xFEFF)
        if ($level) { $text = [regex]::Replace($text, 'DTS:ProtectionLevel="\d"', "DTS:ProtectionLevel=`"$level`"", 1) }
        $text = [regex]::Replace($text, '(<DTS:Property\b[^>]*Sensitive="1"[^>]*>)[^<]*(</DTS:Property>)', '$1$2')
        $text = [regex]::Replace($text, '(?i)(;\s*)?(password|pwd)\s*=[^;"&]*', '')
        [IO.File]::WriteAllText($target.FullName, $text, (New-Object Text.UTF8Encoding($bom)))
    }
}

# ---------------- 4. Revisiones antes de subir ----------------
$secretos = Get-ChildItem $projPath -Recurse -File | Where-Object Extension -in '.dtsx', '.dtproj', '.params', '.database', '.conmgr', '.txt', '.manifest' |
    Select-String -Pattern '(?i)\b(password|pwd)\s*=\s*[^;"''<>\s&]{2,}|Sensitive="1"(?![^>]*Encrypted)[^>]*>[^<\s][^<]*<' | ForEach-Object { "$($_.Path.Substring($repoPath.Length + 1)):$($_.LineNumber)" }
$ispacFile = Join-Path $projPath "$Proyecto.ispac"
if (Test-Path $ispacFile) {
    $z = [IO.Compression.ZipFile]::OpenRead($ispacFile)
    foreach ($e in $z.Entries) {
        $sr = New-Object IO.StreamReader($e.Open()); $t = $sr.ReadToEnd(); $sr.Close()
        if ($t -match '(?i)\b(password|pwd)\s*=\s*[^;"''<>\s&]{2,}' -or $t -match 'Sensitive="1"(?![^>]*Encrypted)[^>]*>[^<\s][^<]*<') { $secretos += "$Proyecto.ispac → $($e.FullName)" }
    }
    $z.Dispose()
}
if ($secretos) {
    Invoke-Git @('checkout', '--', $projRel) | Out-Null
    throw "Hay contraseñas escritas; no se sube nada y se revirtió tu copia. Revisa: $($secretos -join ', ')"
}

Write-Host "`n== Cambios reales en tu copia (sin contar finales de línea):" -ForegroundColor Cyan
Invoke-Git @('diff', '--ignore-cr-at-eol', '--stat', '--', $projRel) | ForEach-Object { Write-Host "   $_" }
$soloEol = -not (Invoke-Git @('diff', '--ignore-cr-at-eol', '--name-only', '--', $projRel))
if ($soloEol) { Write-Host "   (no hay cambios de contenido: solo finales de línea o nada)" -ForegroundColor Green }
if ($Fase -eq 'Preparar') { Write-Host "`nRevisa con: git -C $repoPath diff --ignore-cr-at-eol -- $projRel`nPara subir: -Fase Subir -Confirmo -Mensaje 'fix: ...'"; return }

# ---------------- 5. Subir ----------------
if (-not $Confirmo) { throw "Para subir hace falta -Confirmo (lo dio Deimar en el chat)." }
if ($Mensaje -notmatch '^(feat|fix|chore|docs|refactor|perf|test|build|ci|style)(\([^)]+\))?: \S.{2,}$') { throw "Mensaje inválido. Formato del equipo: «tipo: descripción en español», p. ej. «fix: alinea X con lo desplegado en SQLDATAMETRICS»." }
if ($soloEol) { Write-Host "Nada que subir."; return }
Invoke-Git @('add', '--', $projRel) | Out-Null
$cuerpo = "Toma como base lo desplegado en $servidor SSISDB\$Carpeta\$Proyecto (versión $($dep.Version), $($dep.Fecha), $($dep.Por))." + $(if ($Fuente) { " Exportación usada: $Fuente." } else { '' })
Invoke-Git @('commit', '-q', '-m', $Mensaje, '-m', $cuerpo) | Out-Null
$branch = $main.Substring($main.IndexOf('/') + 1)
Invoke-Git @('push', 'origin', "HEAD:refs/heads/$branch") | Out-Null
$h = (Invoke-Git @('log', '-1', '--format=%h')) -join ''
Write-Host "Subido: commit $h a $branch de $Repo. Vuelve a comparar en el cockpit («Git vs. desplegado» → Traer de Git y comparar)." -ForegroundColor Green
