<#
.SYNOPSIS
  Atualizador automático do Suporte Appelsoft (Cliente e Equipe).

.COMO CHEGA NA MÁQUINA
  O build (custom-windows.yml) coloca este script e o atualizacao.json dentro do
  instalador. A instalação copia os dois para a pasta do app (Program Files\<app>,
  onde só administradores escrevem) e roda "atualizar.ps1 -Registrar", que cria a
  tarefa "<app> - Atualizador" (SYSTEM, a cada hora e no boot).
  Não precisa de script de instalação à parte.

.COMO FUNCIONA
  1. Versão instalada de fato: a marca "APPELSOFT_VERSAO=x;" gravada no binário
     (librustdesk.dll ou exe). Binário antigo, sem marca: vale o atualizacao.json,
     que também diz o canal:
       {"versao": "1.5.3.42", "canal": "https://remoto.appelsoft.com.br/download/versao.json"}
  2. Lê o canal -> {versao, sha256, url}. Só aceita https://remoto.appelsoft.com.br.
  3. Se a publicada for maior: baixa, confere o SHA-256 e roda --silent-install,
     com tempo máximo. Hash divergente = nada é executado.
  4. Confere de verdade: a versão no binário tem de ser a publicada e o serviço tem
     de responder o ID. Se não, tenta mais uma vez; se falhar de novo, registra o
     erro e a próxima execução (1 hora) tenta outra vez.
  5. Não atualiza com sessão aberta (alguém acessando a máquina ou, na Equipe,
     o técnico acessando outra). Tenta de novo na próxima execução.

  Log: C:\ProgramData\<app>\atualizador.log
  Rodar à mão (PowerShell como administrador):
    & "C:\Program Files\SuporteAppelsoft\atualizar.ps1" -Forcar
#>
param(
    # Cria/atualiza a tarefa agendada e sai (chamado pela instalação).
    [switch]$Registrar,
    # Reinstala mesmo se a versão publicada não for maior (teste).
    [switch]$Forcar
)

$ErrorActionPreference = "Stop"

$Dominio    = "remoto.appelsoft.com.br"
$PastaApp   = $PSScriptRoot
$NomeApp    = Split-Path $PastaApp -Leaf
$Exe        = Join-Path $PastaApp "$NomeApp.exe"
$ArqConfig  = Join-Path $PastaApp "atualizacao.json"
$Dados      = Join-Path $env:ProgramData $NomeApp
$Log        = Join-Path $Dados "atualizador.log"
$Download   = Join-Path $Dados "download"
$NomeTarefa = "$NomeApp - Atualizador"
$TamanhoMax = 300MB

function Write-Log([string]$Mensagem) {
    try {
        if ((Test-Path $Log) -and (Get-Item $Log).Length -gt 1MB) {
            Move-Item $Log "$Log.old" -Force
        }
        $linha = "{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $Mensagem
        Add-Content -Path $Log -Value $linha -Encoding UTF8
    } catch {}
    Write-Host $Mensagem
}

function ConvertTo-Versao([string]$Texto) {
    if ($Texto -match '^\s*(\d+(\.\d+){1,3})') { return [version]$Matches[1] }
    return $null
}

function Test-UrlPermitida([string]$Url) {
    try { $u = [Uri]$Url } catch { return $false }
    return ($u.Scheme -eq "https" -and $u.Host -eq $Dominio -and $u.Port -eq 443)
}

function Set-AclSomenteAdmins([string]$Caminho) {
    # Só SYSTEM e Administradores escrevem; Usuários só leem. Sem herança.
    # Impede um usuário comum de trocar o instalador baixado, que roda como SYSTEM.
    & icacls $Caminho /setowner "*S-1-5-32-544" /T /C /Q | Out-Null
    $itens = @(Get-Item $Caminho -Force) + @(Get-ChildItem $Caminho -Recurse -Force)
    foreach ($item in $itens) {
        if ($item.PSIsContainer) {
            $acl = New-Object Security.AccessControl.DirectorySecurity
            $heranca = [Security.AccessControl.InheritanceFlags]"ContainerInherit, ObjectInherit"
        } else {
            $acl = New-Object Security.AccessControl.FileSecurity
            $heranca = [Security.AccessControl.InheritanceFlags]::None
        }
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($p in @(@("S-1-5-18", "FullControl"), @("S-1-5-32-544", "FullControl"), @("S-1-5-32-545", "ReadAndExecute"))) {
            $sid = New-Object Security.Principal.SecurityIdentifier $p[0]
            $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule $sid, $p[1], $heranca, "None", "Allow"))
        }
        Set-Acl -LiteralPath $item.FullName -AclObject $acl
    }
}

function Set-PermissaoDisparo {
    # Deixa usuários autenticados DISPARAREM a tarefa (botão "Verificar atualização" do app).
    # Só ler e executar (GRGX): ninguém além de administradores altera a tarefa, e ela
    # continua rodando só este script, que baixa do domínio fixo e confere o SHA-256.
    try {
        $svc = New-Object -ComObject Schedule.Service
        $svc.Connect()
        $tarefa = $svc.GetFolder("\").GetTask($NomeTarefa)
        $sd = $tarefa.GetSecurityDescriptor(0xF)
        # O Windows guarda GRGX como 0x1200a9. Só grava se faltar: regravar a tarefa
        # enquanto ela roda interrompe a própria atualização.
        if ($sd -notmatch '\(A;[^;]*;(GRGX|0x1200a9);;;AU\)') {
            $tarefa.SetSecurityDescriptor($sd + "(A;;GRGX;;;AU)", 0)
            Write-Log "Permissão para usuários dispararem a tarefa aplicada."
        }
    } catch {
        Write-Log "Não aplicou a permissão de disparo: $($_.Exception.Message)"
    }
}

$ArgumentosTarefa = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
# Definição atual da tarefa: de hora em hora, no máximo 55 minutos por execução.
$IntervaloTarefa = "PT1H"
$LimiteTarefa    = "PT55M"

# $true se a tarefa existe, roda este script e já está na definição atual.
function Test-TarefaAtual {
    $t = Get-ScheduledTask -TaskName $NomeTarefa -ErrorAction SilentlyContinue
    if (-not $t -or $t.Actions.Count -ne 1 -or $t.Actions[0].Arguments -ne $ArgumentosTarefa) { return $false }
    $repeticao = @($t.Triggers | ForEach-Object { $_.Repetition.Interval }) -contains $IntervaloTarefa
    return ($repeticao -and $t.Settings.ExecutionTimeLimit -eq $LimiteTarefa)
}

# Tarefa criada por este script (PowerShell, Equipe). A do Cliente é criada pelo
# schtasks na instalação e não é regravada por aqui.
function Test-TarefaDestaScript {
    $t = Get-ScheduledTask -TaskName $NomeTarefa -ErrorAction SilentlyContinue
    return ($t -and $t.Actions.Count -eq 1 -and $t.Actions[0].Arguments -match '-ExecutionPolicy Bypass')
}

function Register-Tarefa([switch]$MesmoRodando) {
    if (Test-TarefaAtual) {
        Set-PermissaoDisparo
        return
    }
    $existente = Get-ScheduledTask -TaskName $NomeTarefa -ErrorAction SilentlyContinue
    if (-not $MesmoRodando -and $existente -and $existente.State -eq 'Running') {
        # Regravar a tarefa enquanto ela roda interrompe a própria atualização.
        # A execução normal regrava no fim (Update-TarefaNoFim).
        Write-Log "Tarefa em execução: nova definição (de hora em hora) fica para o fim da execução."
        Set-PermissaoDisparo
        return
    }
    $acao = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument $ArgumentosTarefa
    # De hora em hora (com até 10 min sorteados por máquina) e 5 a 15 min depois do boot.
    $periodico = New-ScheduledTaskTrigger -Once -At (Get-Date).Date.AddHours(6) `
        -RepetitionInterval (New-TimeSpan -Hours 1) -RandomDelay (New-TimeSpan -Minutes 10)
    # Sem duração = repete sem fim.
    $periodico.Repetition.Duration = ""
    $boot = New-ScheduledTaskTrigger -AtStartup
    $boot.Delay = "PT{0}M" -f (Get-Random -Minimum 5 -Maximum 16)
    $config = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 55) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId "S-1-5-18" -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $NomeTarefa -Action $acao -Trigger @($periodico, $boot) -Settings $config `
        -Principal $principal -Description "Atualiza o $NomeApp a partir de https://$Dominio (confere SHA-256)." -Force | Out-Null
    Write-Log "Tarefa '$NomeTarefa' registrada (de hora em hora e no boot)."
    Set-PermissaoDisparo
}

# Último passo de toda execução normal: se a tarefa (da Equipe) ainda está na
# definição antiga (4 em 4 horas), regrava. Se isso encerrar esta execução, tudo
# já foi feito.
function Update-TarefaNoFim {
    try {
        if ((Test-TarefaDestaScript) -and -not (Test-TarefaAtual)) {
            Write-Log "Atualizando a tarefa para rodar de hora em hora."
            Register-Tarefa -MesmoRodando
        }
    } catch {
        Write-Log "Não regravou a tarefa: $($_.Exception.Message)"
    }
}

function Test-SessaoAberta {
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name = '$NomeApp.exe'")
        # Alguém acessando esta máquina: o RustDesk abre um processo "--cm".
        if ($procs | Where-Object { $_.CommandLine -match '--cm' }) { return $true }
        # Equipe acessando outra máquina: a sessão roda na janela principal (sem --service,
        # --server, --tray). Com sessão, ela tem conexão TCP aberta fora da 443 (API).
        $ui = @($procs | Where-Object { $_.CommandLine -notmatch '--(service|server|tray|cm)' })
        foreach ($p in $ui) {
            $tcp = @(Get-NetTCPConnection -OwningProcess $p.ProcessId -State Established -ErrorAction SilentlyContinue |
                Where-Object { $_.RemotePort -ne 443 -and $_.RemoteAddress -notmatch '^(127\.|::1$)' })
            if ($tcp.Count -gt 0) { return $true }
        }
    } catch {}
    return $false
}

# Versão gravada no binário ("APPELSOFT_VERSAO=1.5.3.43;"), lida sem executar nada.
# Flutter: o código fica no librustdesk.dll; Sciter (32 bits): no próprio exe.
# $null = binário antigo, de antes da marca.
function Get-VersaoBinario {
    $marca = [Text.Encoding]::ASCII.GetBytes("APPELSOFT_VERSAO=")
    foreach ($arq in @((Join-Path $PastaApp "librustdesk.dll"), $Exe)) {
        if (-not (Test-Path $arq)) { continue }
        try {
            $fs = [IO.File]::Open($arq, 'Open', 'Read', 'ReadWrite, Delete')
            try {
                $bytes = New-Object byte[] $fs.Length
                $lido = 0
                while ($lido -lt $bytes.Length) {
                    $n = $fs.Read($bytes, $lido, $bytes.Length - $lido)
                    if ($n -le 0) { break }
                    $lido += $n
                }
            } finally { $fs.Dispose() }
            # Latin1 mantém 1 caractere por byte: a posição do texto é a do arquivo.
            $texto = [Text.Encoding]::GetEncoding(28591).GetString($bytes)
            $m = [regex]::Match($texto, 'APPELSOFT_VERSAO=(\d+(\.\d+){1,3});')
            # 0.0.0.0 = build local, sem número de publicação.
            if ($m.Success -and $m.Groups[1].Value -ne "0.0.0.0") { return [version]$m.Groups[1].Value }
        } catch {}
    }
    return $null
}

# Roda o exe com argumentos, espera no máximo $Segundos e devolve a saída.
# Se passar do tempo, encerra o processo (nunca fica preso).
function Invoke-ExeComTempo([string]$Argumentos, [int]$Segundos = 30) {
    try {
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $Exe
        $psi.Arguments = $Argumentos
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $p = [Diagnostics.Process]::Start($psi)
        $leitura = $p.StandardOutput.ReadToEndAsync()
        if (-not $p.WaitForExit($Segundos * 1000)) {
            & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null
            return ""
        }
        return ([string]$leitura.Result).Trim()
    } catch {
        return ""
    }
}

# Versão instalada: a do binário; sem marca (versão antiga), a do atualizacao.json.
function Get-VersaoInstalada {
    $bin = Get-VersaoBinario
    $json = $null
    try { $json = ConvertTo-Versao ([string](Get-Content $ArqConfig -Raw | ConvertFrom-Json).versao) } catch {}
    if ($bin -and $json -and $bin -ne $json) {
        Write-Log "Atenção: binário na versão $bin, mas atualizacao.json diz $json. Vale a do binário."
    }
    if ($bin) { return $bin }
    return $json
}

# Instala e confere. Devolve $null se deu certo, ou o motivo da falha.
function Install-Versao([string]$Arquivo, [version]$VersaoPub) {
    Write-Log "Instalando com --silent-install ..."
    # Espera só o instalador (não os programas que ele abre), com tempo máximo.
    # Antes: Start-Process -Wait esperava também o app aberto pelo instalador e
    # o atualizador ficava preso para sempre.
    $p = Start-Process -FilePath $Arquivo -ArgumentList "--silent-install" -PassThru -WindowStyle Hidden
    if (-not $p.WaitForExit($TempoInstalacaoMin * 60 * 1000)) {
        & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null
        return "o instalador não terminou em $TempoInstalacaoMin minutos (encerrado)"
    }

    # O pacote extrai e chama o instalador interno, que pode seguir depois de o
    # pacote sair. Confere a versão no binário e o ID do serviço por até 8 minutos.
    $limite = (Get-Date).AddMinutes(8)
    $versaoNova = $null
    $id = ""
    do {
        Start-Sleep -Seconds 10
        $versaoNova = Get-VersaoBinario
        if (-not $versaoNova) {
            try { $versaoNova = ConvertTo-Versao ([string](Get-Content $ArqConfig -Raw | ConvertFrom-Json).versao) } catch { $versaoNova = $null }
        }
        if ($versaoNova -and $versaoNova -ge $VersaoPub) {
            $id = Invoke-ExeComTempo "--get-id" 30
        }
    } while ((-not $versaoNova -or $versaoNova -lt $VersaoPub -or [string]::IsNullOrWhiteSpace($id)) -and (Get-Date) -lt $limite)

    if (-not $versaoNova -or $versaoNova -lt $VersaoPub) {
        return "depois da instalação a versão continua $versaoNova (esperada $VersaoPub)"
    }
    if ([string]::IsNullOrWhiteSpace($id)) {
        return "versão $versaoNova instalada, mas o serviço não respondeu o ID"
    }
    Write-Log "Conferido: versão $versaoNova no binário, serviço respondeu o ID $id."
    return $null
}

$TempoInstalacaoMin = 10
$Tentativas = 2

function Invoke-Atualizacao {
    if (-not (Test-Path $Exe))       { Write-Log "Não instalado ($Exe). Nada a fazer."; return }
    if (-not (Test-Path $ArqConfig)) { Write-Log "Sem $ArqConfig. Nada a fazer."; return }

    $config = Get-Content $ArqConfig -Raw | ConvertFrom-Json
    $canal = [string]$config.canal
    if (-not (Test-UrlPermitida $canal)) { throw "Canal recusado (só https://$Dominio): '$canal'" }
    $versaoInst = Get-VersaoInstalada

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    # 1. Versão publicada no canal
    $info = Invoke-RestMethod -Uri $canal -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 60 `
        -Headers @{ "Cache-Control" = "no-cache" }
    $versaoPub = ConvertTo-Versao ([string]$info.versao)
    $hashPub   = ([string]$info.sha256).Trim().ToUpperInvariant()
    $urlPub    = [string]$info.url
    if (-not $versaoPub)                     { throw "Canal sem 'versao' válida: '$($info.versao)'" }
    if ($hashPub -notmatch '^[0-9A-F]{64}$') { throw "Canal sem 'sha256' válido." }
    if (-not (Test-UrlPermitida $urlPub))    { throw "URL recusada (só https://$Dominio): '$urlPub'" }

    # 2. Comparação
    if (-not $Forcar -and $versaoInst -and $versaoPub -le $versaoInst) {
        Write-Log "Em dia. Instalada $versaoInst, publicada $versaoPub."
        return
    }
    Write-Log "Atualização disponível: instalada $versaoInst -> publicada $versaoPub."

    if (Test-SessaoAberta) {
        Write-Log "Há sessão de acesso aberta. Adiado para a próxima execução (1 hora)."
        return
    }

    # 3. Download (pasta protegida)
    if (Test-Path $Download) { Remove-Item $Download -Recurse -Force }
    New-Item -ItemType Directory -Path $Download -Force | Out-Null
    $arquivo = Join-Path $Download "$NomeApp-$versaoPub-setup.exe"
    Write-Log "Baixando a versão $versaoPub ..."
    Invoke-WebRequest -Uri $urlPub -OutFile $arquivo -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 900

    $tamanho = (Get-Item $arquivo).Length
    if ($tamanho -le 0 -or $tamanho -gt $TamanhoMax) { throw "Tamanho inesperado do download: $tamanho bytes." }

    # 4. SHA-256: sem conferir, não executa
    $hashBaixado = (Get-FileHash -Path $arquivo -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($hashBaixado -ne $hashPub) {
        Remove-Item $arquivo -Force -ErrorAction SilentlyContinue
        throw "SHA-256 DIVERGENTE. Esperado $hashPub, baixado $hashBaixado. Arquivo apagado, nada executado."
    }
    Write-Log "SHA-256 conferido."

    # 5. Instalação silenciosa por cima (mantém ID, senha e login), com conferência
    #    e nova tentativa.
    for ($t = 1; $t -le $Tentativas; $t++) {
        if (Test-SessaoAberta) {
            Write-Log "Sessão aberta antes de instalar. Adiado para a próxima execução (1 hora)."
            return
        }
        $falha = Install-Versao $arquivo $versaoPub
        if (-not $falha) {
            Remove-Item $Download -Recurse -Force -ErrorAction SilentlyContinue
            Write-Log "Atualizado para $versaoPub (tentativa $t de $Tentativas)."
            return
        }
        Write-Log "Tentativa $t de ${Tentativas} falhou: $falha."
        if ($t -lt $Tentativas) { Start-Sleep -Seconds 60 }
    }
    throw "Não concluiu a atualização para $versaoPub depois de $Tentativas tentativas. Tenta de novo na próxima execução (1 hora)."
}

# Equipe: copia os logs do serviço do Windows (que roda como SYSTEM e grava numa
# pasta que o usuário não lê) para C:\ProgramData\<app>\servico. A Equipe envia
# essa pasta para o Diagnóstico do painel. Só os últimos 3 dias; arquivo com
# prefixo "servico-<pasta>-" para não confundir com os logs do usuário.
function Copy-LogsServico {
    if ($NomeApp -notmatch 'Equipe') { return }
    $origem = Join-Path $env:SystemRoot "System32\config\systemprofile\AppData\Roaming\$NomeApp\log"
    $destino = Join-Path $Dados "servico"
    if (-not (Test-Path $origem)) { return }
    $limite = (Get-Date).AddDays(-3)
    New-Item -ItemType Directory -Path $destino -Force | Out-Null
    foreach ($f in Get-ChildItem $origem -Recurse -File -Filter *.log -ErrorAction SilentlyContinue) {
        if ($f.LastWriteTime -lt $limite -or $f.Length -gt 20MB) { continue }
        $sub = Split-Path (Split-Path $f.FullName -Parent) -Leaf
        if ($f.DirectoryName -eq $origem) { $sub = "raiz" }
        $pasta = Join-Path $destino $sub
        New-Item -ItemType Directory -Path $pasta -Force | Out-Null
        $alvo = Join-Path $pasta ("servico-$sub-" + $f.Name)
        $copia = Get-Item $alvo -ErrorAction SilentlyContinue
        if ($copia -and $copia.Length -eq $f.Length -and $copia.LastWriteTime -ge $f.LastWriteTime) { continue }
        try {
            # O serviço mantém o arquivo aberto: lê com compartilhamento.
            $fs = [IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite, Delete')
            try {
                $out = [IO.File]::Create($alvo)
                try { $fs.CopyTo($out) } finally { $out.Dispose() }
            } finally { $fs.Dispose() }
            (Get-Item $alvo).LastWriteTime = $f.LastWriteTime
        } catch {}
    }
    foreach ($c in Get-ChildItem $destino -Recurse -File -ErrorAction SilentlyContinue) {
        if ($c.LastWriteTime -lt $limite) { Remove-Item $c.FullName -Force -ErrorAction SilentlyContinue }
    }
}

try {
    New-Item -ItemType Directory -Path $Dados -Force | Out-Null
    Set-AclSomenteAdmins $Dados

    if ($Registrar) {
        Register-Tarefa
        exit 0
    }
    # Instalações que registraram a tarefa antes da permissão de disparo ganham ela aqui.
    Set-PermissaoDisparo

    try { Copy-LogsServico } catch { Write-Log "Não copiou os logs do serviço: $($_.Exception.Message)" }

    Invoke-Atualizacao
    $codigo = 0
}
catch {
    Write-Log "ERRO: $($_.Exception.Message)"
    $codigo = 1
}
# Por último: tarefa antiga (4 em 4 horas) passa para de hora em hora.
if (-not $Registrar) { Update-TarefaNoFim }
exit $codigo
