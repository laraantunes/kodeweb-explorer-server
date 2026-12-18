<#
.SYNOPSIS
  Atualiza o KodeWeb Explorer Server pelo instalador da última release, sem janelas.

.DESCRIPTION
  1. Consulta a última release no GitHub e compara com a versão instalada (arquivo VERSION).
  2. Baixa o instalador novo e confere o SHA-256 informado pelo GitHub (sem hash, não instala).
  3. Guarda o instalador da versão atual, para voltar a ela se a nova não funcionar.
  4. Instala sem janelas (mantém a pasta, o acesso, a porta e os dados) e confere se o Explorer responde.
  5. Se não responder, reinstala a versão anterior.
  O resultado fica em <dados>\server-update.json (lido pelo Explorer) e o registro em <dados>\logs\update.log.

.EXAMPLE
  .\update.ps1            # atualiza se houver versão nova
.EXAMPLE
  .\update.ps1 -Check     # só verifica, não instala
.EXAMPLE
  .\update.ps1 -Tag v1.0.2-test.1   # instala uma release específica (testes; aceita pré-lançamento)
#>
[CmdletBinding()]
param(
    # Só verifica se há versão nova (não precisa de administrador)
    [switch]$Check,

    # Instala uma release específica, mesmo que não seja mais nova
    [string]$Tag,

    [string]$Repo = 'laraantunes/kodeweb-explorer-server'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$ServiceId = 'KodeWebExplorer'
$Root = $PSScriptRoot
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$AssetPattern = '^KodeWeb-Explorer-Server-Setup-.+\.exe$'

# ---------------------------------------------------------------- configuração do serviço instalado
# A porta e a pasta de dados ficam no XML do serviço (gravado pelo server.ps1 install)
function Get-ServiceEnv {
    $xmlFile = Join-Path $Root "service\$ServiceId.xml"
    $envs = @{}
    if (Test-Path -LiteralPath $xmlFile) {
        foreach ($node in ([xml](Get-Content -LiteralPath $xmlFile -Raw -Encoding UTF8)).service.env) { $envs[$node.name] = $node.value }
    }
    return $envs
}
$ServiceEnv = Get-ServiceEnv
$DataDir = if ($ServiceEnv['KODEWEB_EXPLORER_DATA_DIR']) { $ServiceEnv['KODEWEB_EXPLORER_DATA_DIR'].Replace('/', '\') } else { Join-Path $env:ProgramData 'KodeWeb Explorer' }
$Port = if ($ServiceEnv['KWX_PORT']) { [int]$ServiceEnv['KWX_PORT'] } else { 8082 }
$UpdatesDir = Join-Path $DataDir 'updates'
$LogsDir = Join-Path $DataDir 'logs'
$StatusFile = Join-Path $DataDir 'server-update.json'

function Write-Log([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
    Write-Host $line
    if (-not $Check) {
        New-Item -ItemType Directory -Force -Path $LogsDir | Out-Null
        [IO.File]::AppendAllText((Join-Path $LogsDir 'update.log'), $line + "`r`n", $Utf8)
    }
}

function Write-Status([hashtable]$Status) {
    $Status['at'] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $Status['installed'] = Get-InstalledVersion
    New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
    [IO.File]::WriteAllText($StatusFile, ($Status | ConvertTo-Json -Compress), $Utf8)
}

function Get-InstalledVersion {
    $file = Join-Path $Root 'VERSION'
    if (Test-Path -LiteralPath $file) { return (Get-Content -LiteralPath $file -Raw).Trim() }
    return '0.0.0'
}

# "v1.2.3" ou "1.2.3-test.1" viram [version] 1.2.3 (o sufixo não conta na comparação)
function ConvertTo-Version([string]$Text) {
    $m = [regex]::Match($Text, '(\d+)\.(\d+)\.(\d+)')
    if (-not $m.Success) { return [version]'0.0.0' }
    return [version]"$($m.Groups[1].Value).$($m.Groups[2].Value).$($m.Groups[3].Value)"
}

# ---------------------------------------------------------------- GitHub
function Get-Release([string]$Which) {
    $url = if ($Which) { "https://api.github.com/repos/$Repo/releases/tags/$Which" } else { "https://api.github.com/repos/$Repo/releases/latest" }
    try {
        $release = Invoke-RestMethod -Uri $url -Headers @{ 'User-Agent' = 'KodeWebExplorerServer-Updater'; 'Accept' = 'application/vnd.github+json' } -TimeoutSec 30
    } catch {
        $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        if ($status -eq 404) { throw $(if ($Which) { "A release $Which não existe no GitHub." } else { 'Nenhuma release publicada no GitHub.' }) }
        if ($status -eq 403) { throw 'O GitHub limitou as consultas deste endereço por enquanto. A próxima tentativa sai mais tarde.' }
        throw "Sem acesso ao GitHub: $($_.Exception.Message)"
    }
    $asset = @($release.assets | Where-Object { $_.name -match $AssetPattern }) | Select-Object -First 1
    if (-not $asset) { throw "A release $($release.tag_name) não tem o instalador anexado." }
    $digest = [regex]::Match([string]$asset.digest, '^sha256:([0-9a-f]{64})$')
    if (-not $digest.Success) { throw "O GitHub não informou o SHA-256 do instalador da release $($release.tag_name)." }
    return [pscustomobject]@{
        Tag = $release.tag_name
        Version = $release.tag_name.TrimStart('v')
        Url = $asset.browser_download_url
        Name = $asset.name
        Sha256 = $digest.Groups[1].Value
    }
}

# Baixa (ou reaproveita) o instalador e confere o hash
function Get-Installer($Release) {
    New-Item -ItemType Directory -Force -Path $UpdatesDir | Out-Null
    $file = Join-Path $UpdatesDir $Release.Name
    if (Test-Path -LiteralPath $file) {
        if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLower() -eq $Release.Sha256) { return $file }
        Remove-Item -LiteralPath $file -Force
    }
    $part = "$file.part"
    Invoke-WebRequest -Uri $Release.Url -OutFile $part -UseBasicParsing -Headers @{ 'User-Agent' = 'KodeWebExplorerServer-Updater' } -TimeoutSec 600
    $hash = (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash.ToLower()
    if ($hash -ne $Release.Sha256) {
        Remove-Item -LiteralPath $part -Force
        throw "O instalador baixado de $($Release.Tag) não confere com o SHA-256 do GitHub."
    }
    Move-Item -LiteralPath $part -Destination $file -Force
    return $file
}

# ---------------------------------------------------------------- instalar e conferir
function Invoke-Installer([string]$File, [string]$Version) {
    $log = Join-Path $LogsDir "setup-$Version.log"
    Write-Log "Instalando $Version sem janelas..."
    # O instalador reaproveita as respostas da instalação anterior (pasta, acesso e porta)
    $proc = Start-Process -FilePath $File -Wait -PassThru -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', "/LOG=`"$log`"")
    Write-Log "Instalador terminou com o código $($proc.ExitCode)."
    return [int]$proc.ExitCode
}

function Test-Server([string]$Version) {
    for ($i = 0; $i -lt 60; $i++) {
        try {
            $res = Invoke-WebRequest "http://127.0.0.1:$Port/login.php" -UseBasicParsing -TimeoutSec 3
            if ($res.StatusCode -eq 200 -and (Get-InstalledVersion) -eq $Version) { return $true }
        } catch { }
        Start-Sleep -Seconds 1
    }
    return $false
}

function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'A atualização precisa rodar como administrador (ou pela tarefa agendada do Server).'
    }
}

# Só uma atualização por vez (tarefa agendada e botão do Explorer ao mesmo tempo)
$mutex = New-Object Threading.Mutex($false, 'Global\KodeWebExplorerServerUpdate')
$owned = $false
# Uma execução anterior que morreu no meio deixa a trava "abandonada": ela passa a ser desta
try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) { Write-Host 'Outra atualização já está em andamento.'; exit 0 }

$current = Get-InstalledVersion
$latest = $null
$previous = $null
$prevFile = $null
$exitCode = 0
$run = {
    $latest = Get-Release $Tag
    $newer = (ConvertTo-Version $latest.Version) -gt (ConvertTo-Version $current)

    if ($Check) {
        if ($newer) { Write-Host "Há uma versão nova: $($latest.Version) (instalada: $current)." } else { Write-Host "O Server está atualizado ($current)." }
        return 0
    }
    if (-not $newer -and -not $Tag) {
        Write-Log "O Server está atualizado ($current)."
        Write-Status @{ state = 'current'; latest = $latest.Version }
        return 0
    }

    Assert-Admin
    if (-not (Get-Service $ServiceId -ErrorAction SilentlyContinue)) { throw 'O serviço do Server não está instalado. Use o instalador.' }
    Write-Log "Atualizando de $current para $($latest.Version)."
    Write-Status @{ state = 'updating'; latest = $latest.Version }

    $newFile = Get-Installer $latest
    # O instalador da versão atual, para voltar se a nova falhar
    try { $previous = Get-Release "v$current"; $prevFile = Get-Installer $previous }
    catch { Write-Log "AVISO: sem o instalador da versão atual ($current) para desfazer: $($_.Exception.Message)" }

    $setupCode = Invoke-Installer $newFile $latest.Version
    # O instalador recusou antes de trocar os arquivos (pasta sumiu, falta o Visual C++): a versão atual continua
    if ($setupCode -ne 0 -and (Test-Server $current)) {
        $reason = "o instalador de $($latest.Version) parou antes de trocar os arquivos (código $setupCode). Detalhes em logs\setup-$($latest.Version).log"
        Write-Log "ERRO: $reason"
        Write-Status @{ state = 'failed'; latest = $latest.Version; error = $reason; rolled_back = $false }
        return 1
    }
    if (Test-Server $latest.Version) {
        Write-Log "Server atualizado para $($latest.Version)."
        Write-Status @{ state = 'updated'; latest = $latest.Version; from = $current }
        # Fica só o instalador da versão instalada
        Get-ChildItem -LiteralPath $UpdatesDir -Filter '*.exe' | Where-Object { $_.Name -ne $latest.Name } | Remove-Item -Force -ErrorAction SilentlyContinue
        return 0
    }

    $reason = "a versão $($latest.Version) não respondeu na porta $Port depois de instalada"
    Write-Log "ERRO: $reason."
    $rolledBack = $false
    if ($previous -and $prevFile) {
        Write-Log "Voltando para $current..."
        Invoke-Installer $prevFile $current | Out-Null
        $rolledBack = Test-Server $current
        Write-Log $(if ($rolledBack) { "Voltou para $current." } else { "ERRO: a volta para $current também não respondeu." })
    }
    Write-Status @{ state = 'failed'; latest = $latest.Version; error = $reason; rolled_back = $rolledBack }
    return 1
}
try {
    # No mesmo escopo (o catch precisa ver $latest); o último valor é o código de saída
    $exitCode = [int](@(. $run)[-1])
} catch {
    $msg = $_.Exception.Message
    Write-Log "ERRO: $msg"
    if (-not $Check) { Write-Status @{ state = 'failed'; latest = $(if ($latest) { $latest.Version } else { '' }); error = $msg; rolled_back = $false } }
    $exitCode = 1
} finally {
    $mutex.ReleaseMutex()
}
exit $exitCode
