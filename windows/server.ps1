<#
.SYNOPSIS
  KodeWeb Explorer Server no Windows.

.DESCRIPTION
  run        Roda nesta janela, sem instalar nada (Ctrl+C encerra).
  install    Instala e inicia o serviço e a tarefa de atualização. Repetir o comando atualiza a configuração e mantém os dados.
  uninstall  Remove o serviço, a tarefa de atualização e a regra de firewall. Os dados e os seus arquivos continuam no disco.
  start, stop, restart, status

.EXAMPLE
  .\server.ps1 install -Files D:\
.EXAMPLE
  .\server.ps1 install -Files D:\Arquivos -Port 8090 -LocalOnly
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('run', 'install', 'uninstall', 'start', 'stop', 'restart', 'status')]
    [string]$Action,

    # Pasta que o Explorer mostra
    [string]$Files,

    [ValidateRange(1, 65535)]
    [int]$Port = 8082,

    # Aceita acesso só deste computador (o Tailscale Serve e outros túneis continuam funcionando)
    [switch]$LocalOnly,

    # Usuário, configurações, Lixeira e registros do Explorer
    [string]$DataDir = (Join-Path $env:ProgramData 'KodeWeb Explorer'),

    # Dá ao serviço permissão de leitura e escrita na pasta informada em -Files
    [switch]$GrantAccess,

    # Grava tudo o que aparece na tela neste arquivo (usado pelo instalador)
    [string]$LogFile,

    # Não atualiza sozinho (a tarefa continua, sem horários, para o "Atualizar agora" do Explorer)
    [switch]$NoAutoUpdate
)

$ErrorActionPreference = 'Stop'
if ($LogFile) { Start-Transcript -LiteralPath $LogFile -Force | Out-Null }

$ServiceId = 'KodeWebExplorer'
# Conta própria do serviço, criada pelo Windows: sem senha e sem privilégios de administrador
$ServiceAccount = "NT SERVICE\$ServiceId"
$FirewallRule = 'KodeWeb Explorer Server'
$UpdateTask = 'KodeWeb Explorer Server - Atualização'

$Root = $PSScriptRoot
$App = Join-Path $Root 'app'
$Runtime = Join-Path $Root 'runtime'
$Franken = Join-Path $Runtime 'frankenphp.exe'
$Wrapper = Join-Path $Root "service\$ServiceId.exe"
$WrapperXml = Join-Path $Root "service\$ServiceId.xml"
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$DataDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DataDir).TrimEnd('\')

function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdmin = (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw 'Abra o PowerShell como administrador e execute de novo.' }
}

function Assert-Package {
    foreach ($file in @($Franken, (Join-Path $App 'index.php'))) {
        if (-not (Test-Path -LiteralPath $file)) { throw "Arquivo não encontrado: $file. Gere o pacote com: npm run build" }
    }
    foreach ($dll in 'vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll') {
        if (-not (Test-Path (Join-Path $env:SystemRoot "System32\$dll"))) {
            throw 'Falta o Microsoft Visual C++ Redistributable (x64). Instale em https://aka.ms/vs/17/release/vc_redist.x64.exe'
        }
    }
}

function Assert-PortFree {
    $used = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($used) {
        $name = (Get-Process -Id $used.OwningProcess -ErrorAction SilentlyContinue).ProcessName
        throw "A porta $Port já está em uso por $name. Escolha outra com -Port."
    }
}

function Resolve-FilesDir {
    if (-not $Files) { throw 'Informe a pasta dos arquivos com -Files. Exemplo: -Files D:\' }
    if (-not (Test-Path -LiteralPath $Files -PathType Container)) { throw "Pasta não encontrada: $Files" }
    $full = (Resolve-Path -LiteralPath $Files).ProviderPath
    # "D:\" precisa da barra; nas outras, ela atrapalharia as aspas dos comandos do Windows
    if ($full -match '^[A-Za-z]:\\$') { return $full }
    return $full.TrimEnd('\')
}

# Aspas e quebras de linha não existem em caminhos do Windows; o % seria expandido pelo serviço
function Assert-SafePath([string]$Path) {
    if ($Path -match '["%\r\n]') { throw "Este caminho tem um caractere que não é aceito: $Path" }
}

# A instalação restringe as permissões da pasta de dados: ela precisa ser só do Explorer
function Assert-DataDir([string]$FilesDir) {
    if ($DataDir -match '^[A-Za-z]:$' -or $DataDir -eq $FilesDir) {
        throw "Escolha uma pasta só para os dados em -DataDir, diferente da pasta dos arquivos: $DataDir"
    }
    if (-not (Test-Path -LiteralPath $DataDir)) { return }
    $items = @(Get-ChildItem -LiteralPath $DataDir -Force)
    if ($items.Count -gt 0 -and -not (Test-Path -LiteralPath (Join-Path $DataDir '.env'))) {
        throw "A pasta de dados já existe e tem outros arquivos: $DataDir. Escolha outra com -DataDir."
    }
}

function Initialize-Data([string]$FilesDir) {
    foreach ($dir in $DataDir, (Join-Path $DataDir 'tmp'), (Join-Path $DataDir 'logs')) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    # Primeira execução: pasta sugerida e terminal só neste computador. Depois, valem as Opções do Explorer.
    $envFile = Join-Path $DataDir '.env'
    if (-not (Test-Path -LiteralPath $envFile)) {
        $text = "LOCAL_ENV=`"0`"`nWORKSPACE_PATH=`"$($FilesDir.Replace('\', '/'))`"`nTERMINAL_MODE=`"local`"`n"
        [IO.File]::WriteAllText($envFile, $text, $Utf8)
    }
}

function Write-PhpIni([string]$Dir) {
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    $ini = [IO.File]::ReadAllText((Join-Path $Root 'config\php.ini'))
    $ext = (Join-Path $Runtime 'ext').Replace('\', '/')
    $ini = $ini.Replace('extension_dir = "ext"', "extension_dir = `"$ext`"")
    [IO.File]::WriteAllText((Join-Path $Dir 'php.ini'), $ini, $Utf8)
}

function Get-ServerEnv([string]$PhpIniDir) {
    $tmp = Join-Path $DataDir 'tmp'
    return [ordered]@{
        KWX_PORT                  = "$Port"
        KWX_BIND                  = $(if ($LocalOnly) { '127.0.0.1' } else { '0.0.0.0' })
        KWX_APP                   = $App.Replace('\', '/')
        KODEWEB_EXPLORER_DATA_DIR = $DataDir.Replace('\', '/')
        KWX_SERVER_ROOT           = $Root.Replace('\', '/')
        PHPRC                     = $PhpIniDir
        PHP_INI_SCAN_DIR          = ''
        TEMP                      = $tmp
        TMP                       = $tmp
        XDG_DATA_HOME             = Join-Path $DataDir 'caddy'
        XDG_CONFIG_HOME           = Join-Path $DataDir 'caddy'
    }
}

function Write-ServiceXml([System.Collections.IDictionary]$ServerEnv) {
    $esc = { param($s) [Security.SecurityElement]::Escape($s) }
    $lines = @(
        '<service>'
        "  <id>$ServiceId</id>"
        '  <name>KodeWeb Explorer Server</name>'
        '  <description>Acesso aos arquivos deste computador pelo navegador.</description>'
        "  <executable>$(& $esc $Franken)</executable>"
        "  <arguments>run --config `"$(& $esc (Join-Path $Root 'config\Caddyfile'))`"</arguments>"
        "  <workingdirectory>$(& $esc $Runtime)</workingdirectory>"
    )
    foreach ($key in $ServerEnv.Keys) {
        $lines += "  <env name=`"$key`" value=`"$(& $esc $ServerEnv[$key])`"/>"
    }
    $lines += @(
        '  <startmode>Automatic</startmode>'
        '  <stoptimeout>15 sec</stoptimeout>'
        '  <onfailure action="restart" delay="10 sec"/>'
        '  <resetfailure>1 hour</resetfailure>'
        "  <logpath>$(& $esc (Join-Path $DataDir 'logs'))</logpath>"
        '  <log mode="roll-by-size">'
        '    <sizeThreshold>5120</sizeThreshold>'
        '    <keepFiles>4</keepFiles>'
        '  </log>'
        '</service>'
    )
    [IO.File]::WriteAllText($WrapperXml, ($lines -join "`r`n"), $Utf8)
}

function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $output = & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Falha em $(Split-Path $Exe -Leaf) $($Arguments[0]) (código $LASTEXITCODE): $($output -join ' ')" }
}

function Set-Permissions {
    # Dados: só administradores, o sistema e o serviço (a pasta guarda a senha e a chave)
    Invoke-Native 'icacls.exe' @($DataDir, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', "${ServiceAccount}:(OI)(CI)M", '/Q')
    # Aplicativo: gravável para a atualização pelas Opções do Explorer. O resto do programa não é.
    Invoke-Native 'icacls.exe' @($App, '/grant', "${ServiceAccount}:(OI)(CI)M", '/Q')
    Invoke-Native 'icacls.exe' @($Root, '/grant', "${ServiceAccount}:(OI)(CI)RX", '/Q')
}

# O serviço faz parte destes grupos; a checagem olha só a pasta principal, não cada subpasta
function Test-FilesAccess([string]$Dir) {
    $sids = @('S-1-1-0', 'S-1-5-11', 'S-1-5-32-545', 'S-1-5-6')
    $sids += (New-Object Security.Principal.NTAccount($ServiceAccount)).Translate([Security.Principal.SecurityIdentifier]).Value
    $modify = [Security.AccessControl.FileSystemRights]::Modify
    $granted = 0
    foreach ($rule in (Get-Acl -LiteralPath $Dir).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -eq 'Allow' -and $sids -contains $rule.IdentityReference.Value) {
            $rights = [int]$rule.FileSystemRights
            # GENERIC_ALL / GENERIC_READ|WRITE|EXECUTE (usados na raiz de unidades)
            if ($rights -band 0x10000000) { return $true }
            if (($rights -band 0xE0000000) -eq 0xE0000000) { $rights = $rights -bor [int]$modify }
            $granted = $granted -bor $rights
        }
    }
    return ($granted -band [int]$modify) -eq [int]$modify
}

function Wait-Server {
    for ($i = 0; $i -lt 40; $i++) {
        try {
            $res = Invoke-WebRequest "http://127.0.0.1:$Port/login.php" -UseBasicParsing -TimeoutSec 3
            if ($res.StatusCode -eq 200) { return $true }
        } catch { Start-Sleep -Milliseconds 500 }
    }
    return $false
}

function Show-Addresses {
    Write-Host ''
    Write-Host "  Neste computador:  http://localhost:$Port"
    if (-not $LocalOnly) {
        Get-NetIPAddress -AddressFamily IPv4 -AddressState Preferred |
            Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } |
            ForEach-Object { Write-Host "  $($_.InterfaceAlias):  http://$($_.IPAddress):$Port" }
    }
    Write-Host ''
}

# Tarefa que roda o update.ps1 como sistema: todo dia de madrugada e depois de ligar o computador.
# O update.ps1 fica na pasta do programa, onde o serviço não grava; o serviço só pode iniciar a tarefa.
function Register-UpdateTask {
    $existing = Get-ScheduledTask -TaskName $UpdateTask -ErrorAction SilentlyContinue
    # A própria atualização reinstala o Server: a tarefa em andamento não é trocada
    if ($existing -and $existing.State -eq 'Running') { return }
    $script = Join-Path $Root 'update.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`""
    $triggers = @()
    if (-not $NoAutoUpdate) {
        $daily = New-ScheduledTaskTrigger -Daily -At '03:30'
        $daily.RandomDelay = 'PT1H'
        $boot = New-ScheduledTaskTrigger -AtStartup
        $boot.Delay = 'PT10M'
        $triggers = @($daily, $boot)
    }
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $params = @{ TaskName = $UpdateTask; Action = $action; Settings = $settings; Principal = $principal; Force = $true
        Description = 'Atualiza o KodeWeb Explorer Server pela última release do GitHub (update.ps1).' }
    if ($triggers.Count) { $params.Trigger = $triggers }
    Register-ScheduledTask @params | Out-Null

    # Permissão de ler e iniciar a tarefa para a conta do serviço (botão "Atualizar agora" do Explorer)
    $sid = (New-Object Security.Principal.NTAccount($ServiceAccount)).Translate([Security.Principal.SecurityIdentifier]).Value
    $svc = New-Object -ComObject 'Schedule.Service'
    $svc.Connect()
    $task = $svc.GetFolder('\').GetTask($UpdateTask)
    $sddl = $task.GetSecurityDescriptor(4)   # só a DACL; a SACL exigiria privilégio de auditoria
    $ace = "(A;;GRGX;;;$sid)"
    if ($sddl -notlike "*$ace*") {
        # Permissões explícitas vêm antes das herdadas (ID): a nova entra no começo da DACL
        $i = $sddl.IndexOf('(')
        $sddl = if ($i -ge 0) { $sddl.Substring(0, $i) + $ace + $sddl.Substring($i) } else { $sddl + $ace }
        $task.SetSecurityDescriptor($sddl, 0)
    }
}

function Remove-UpdateTask {
    if (Get-ScheduledTask -TaskName $UpdateTask -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $UpdateTask -Confirm:$false
    }
}

function Remove-ExistingService {
    if (-not (Get-Service $ServiceId -ErrorAction SilentlyContinue)) { return }
    Stop-Service $ServiceId -Force
    Invoke-Native 'sc.exe' @('delete', $ServiceId)
    for ($i = 0; $i -lt 20 -and (Get-Service $ServiceId -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
    if (Get-Service $ServiceId -ErrorAction SilentlyContinue) {
        throw 'O Windows ainda não removeu o serviço antigo. Feche a janela Serviços e execute de novo.'
    }
}

try {
switch ($Action) {
    'run' {
        Assert-Package
        $filesDir = Resolve-FilesDir
        Assert-PortFree
        Assert-SafePath $filesDir; Assert-SafePath $DataDir; Assert-SafePath $Root
        Assert-DataDir $filesDir
        Initialize-Data $filesDir
        $iniDir = Join-Path $DataDir 'php'
        Write-PhpIni $iniDir
        $serverEnv = Get-ServerEnv $iniDir
        foreach ($key in $serverEnv.Keys) { [Environment]::SetEnvironmentVariable($key, $serverEnv[$key], 'Process') }
        Show-Addresses
        Push-Location $Runtime
        try { & $Franken run --config (Join-Path $Root 'config\Caddyfile') } finally { Pop-Location }
    }

    'install' {
        Assert-Admin
        Assert-Package
        $filesDir = Resolve-FilesDir
        Assert-SafePath $filesDir; Assert-SafePath $DataDir; Assert-SafePath $Root
        Assert-DataDir $filesDir
        Remove-ExistingService
        Assert-PortFree
        Initialize-Data $filesDir
        $iniDir = Join-Path $Root 'service'
        Write-PhpIni $iniDir
        Write-ServiceXml (Get-ServerEnv $iniDir)

        Invoke-Native $Wrapper @('install')
        # A troca da conta precisa vir antes do primeiro início: o WinSW instala como SYSTEM
        Invoke-Native 'sc.exe' @('config', $ServiceId, 'obj=', $ServiceAccount)
        Set-Permissions
        if ($GrantAccess) { Invoke-Native 'icacls.exe' @($filesDir, '/grant', "${ServiceAccount}:(OI)(CI)M", '/Q') }

        Get-NetFirewallRule -DisplayName $FirewallRule -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        if (-not $LocalOnly) {
            New-NetFirewallRule -DisplayName $FirewallRule -Direction Inbound -Action Allow -Protocol TCP `
                -LocalPort $Port -Program $Franken -Profile Private, Domain | Out-Null
        }

        Start-Service $ServiceId
        if (-not (Wait-Server)) { throw "O serviço não respondeu. Veja os registros em $(Join-Path $DataDir 'logs')" }

        if (Test-Path -LiteralPath (Join-Path $Root 'update.ps1')) {
            try { Register-UpdateTask }
            catch { Write-Warning "A atualização automática não foi configurada: $($_.Exception.Message)" }
        }

        Write-Host 'KodeWeb Explorer Server instalado.'
        Show-Addresses
        if (-not (Test-Path -LiteralPath (Join-Path $DataDir 'auth.enc'))) {
            Write-Host 'Abra o primeiro endereço neste computador para criar o usuário e a senha.'
        }
        if (-not (Test-FilesAccess $filesDir)) {
            Write-Warning "O serviço pode não ter permissão para gravar em $filesDir. Se necessário, repita o comando com -GrantAccess."
        }
        if (-not $LocalOnly -and (Get-NetConnectionProfile | Where-Object NetworkCategory -eq 'Public')) {
            Write-Warning 'Há uma rede marcada como Pública no Windows. Nela, outros aparelhos não conseguem acessar. Em casa, mude para Privada.'
        }
    }

    'uninstall' {
        Assert-Admin
        Remove-ExistingService
        Get-NetFirewallRule -DisplayName $FirewallRule -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        Remove-UpdateTask
        Write-Host "Serviço removido. Os dados continuam em $DataDir"
    }

    'start' { Assert-Admin; Start-Service $ServiceId }
    'stop' { Assert-Admin; Stop-Service $ServiceId }
    'restart' { Assert-Admin; Restart-Service $ServiceId }
    'status' {
        $svc = Get-Service $ServiceId -ErrorAction SilentlyContinue
        if ($svc) { Write-Host "Serviço: $($svc.Status)" } else { Write-Host 'Serviço não instalado.' }
    }
}
} catch {
    Write-Host "ERRO: $($_.Exception.Message)"
    if ($LogFile) { Stop-Transcript | Out-Null }
    exit 1
}
if ($LogFile) { Stop-Transcript | Out-Null }
