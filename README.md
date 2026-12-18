# KodeWeb Explorer Server

O [KodeWeb Explorer](https://github.com/laraantunes/kodewebexplorer) como serviço do sistema, com o [FrankenPHP](https://frankenphp.dev) embutido. Não precisa de XAMPP, Apache nem PHP instalado: o Explorer inicia com o computador e fica disponível pelo navegador na rede local ou por um túnel, como o [Tailscale](https://tailscale.com).

> **Estado:** em desenvolvimento. Windows com instalador e Linux com systemd (x64 e arm64), ainda em testes.

## O que vem no pacote

| Pasta | Conteúdo |
|---|---|
| `app/` | KodeWeb Explorer (v3.0.0-ex ou mais novo, com o Modo TV) |
| `runtime/` | FrankenPHP (PHP + servidor web Caddy) |
| `config/` | `Caddyfile` e `php.ini` |
| `service/` | [WinSW](https://github.com/winsw/winsw), que registra o serviço no Windows (só no Windows) |
| `server.ps1` / `server.sh` | Instala, remove e controla o serviço |
| `update.ps1` / `update.sh` | Atualiza o Server inteiro pela última release |

As versões e os hashes SHA-256 de cada download ficam em [versions.json](versions.json). O build confere cada hash antes de usar o arquivo.

## Gerar o pacote

Requer Node.js 20 ou mais novo.

```bash
npm run build                                  # Windows x64, a partir da release do Explorer
node scripts/build.mjs --app ../kodeweb-explorer   # usa a sua cópia local do Explorer
```

O resultado fica em `build/win32-x64/`.

## Releases

Cada release do KodeWeb Explorer gera uma release do Server sozinha: o workflow do Explorer envia o evento `explorer-release` para este repositório, e o `explorer-release.yml` aponta o `versions.json` para o `.zip` novo (com o SHA-256 informado pelo GitHub), sobe a versão de correção do `package.json` (1.0.1 → 1.0.2), cria a tag e publica o instalador pelo `build.yml`. Os Servers instalados recebem a versão nova pela atualização automática.

- O repositório do Explorer precisa do secret `SERVER_RELEASE_TOKEN`: um token do GitHub com permissão **Contents: Read and write** neste repositório. Sem ele, o disparo é pulado.
- Para repetir à mão: **Actions › Explorer release › Run workflow**, com a versão do Explorer (como `v3.0.1-ex`). Se o `versions.json` já usa essa versão, nada é publicado.
- Mudanças só do Server continuam com tag manual (`vX.Y.Z`), que o `build.yml` compila e publica.

## Windows

### Instalador

O GitHub Actions gera `KodeWeb-Explorer-Server-Setup-<versão>.exe` a cada push (artefato **windows-installer**) e o publica na release quando uma tag `v*` é criada. O assistente pergunta a pasta dos arquivos, o tipo de acesso (rede local ou somente este computador), a porta e se a atualização é automática, instala o Microsoft Visual C++ Redistributable se faltar e inicia o serviço. Para atualizar, execute o instalador novo: as respostas anteriores vêm preenchidas e os dados são mantidos.

### Atualização

O `update.ps1`, que vem no pacote, atualiza o Server pelo instalador da última release, sem janelas:

1. Compara a versão instalada (arquivo `VERSION`) com a última release do GitHub.
2. Baixa o instalador e confere o SHA-256 informado pelo GitHub; sem ele, não instala.
3. Guarda o instalador da versão atual e instala a nova, mantendo a pasta, o acesso, a porta e os dados.
4. Confere se o Explorer voltou a responder. Se não, reinstala a versão anterior.

```powershell
# Como administrador, na pasta do Server (C:\Program Files\KodeWeb Explorer Server)
.\update.ps1            # atualiza se houver versão nova
.\update.ps1 -Check     # só verifica
.\update.ps1 -Tag v1.0.2-test.1   # instala uma release específica (testes)
```

O resultado fica em `server-update.json` e o registro em `logs\update.log`, na pasta de dados.

A tarefa agendada **KodeWeb Explorer Server - Atualização** roda o `update.ps1` como SYSTEM todo dia às 3h30 (com até 1 hora de espera aleatória) e 10 minutos depois de ligar o computador. O instalador pergunta se a atualização é automática; desligada, a tarefa continua criada, sem horários, para o botão Atualizar do Explorer poder executá-la. Pelo script, use `-NoAutoUpdate` no `install`. O serviço tem permissão só para executar essa tarefa, não para alterá-la.

O instalador não tem assinatura digital. Na primeira execução, o Windows pode mostrar "O Windows protegeu o computador": clique em **Mais informações** e em **Executar assim mesmo**.

### Script

Requisitos: Windows 10 ou mais novo, x64, e o [Microsoft Visual C++ Redistributable](https://aka.ms/vs/17/release/vc_redist.x64.exe), que costuma já estar instalado.

Abra o PowerShell **como administrador** na pasta do pacote:

```powershell
# Instala e inicia o serviço, mostrando D:\ no Explorer
.\server.ps1 install -Files D:\

# Só para acesso por este computador e por túneis (Tailscale Serve, cloudflared)
.\server.ps1 install -Files D:\ -LocalOnly

# Roda nesta janela, sem instalar (não precisa de administrador)
.\server.ps1 run -Files D:\ -Port 8090

.\server.ps1 status | start | stop | restart | uninstall
```

Se o Windows bloquear o script, execute antes, na mesma janela: `Set-ExecutionPolicy -Scope Process Bypass`.

Depois de instalar, abra `http://localhost:8082` **no próprio computador** para criar o usuário e a senha. De outro aparelho, a primeira instalação pede o código gravado em `setup-code.php`, na pasta de dados.

### Opções

| Opção | Padrão | Uso |
|---|---|---|
| `-Files` | (obrigatória) | Pasta que o Explorer mostra |
| `-Port` | `8082` | Porta do servidor |
| `-LocalOnly` | desligada | Aceita conexões só deste computador. Sem ela, a porta é liberada no firewall para redes **Privadas** e de domínio |
| `-DataDir` | `C:\ProgramData\KodeWeb Explorer` | Usuário, configurações, Lixeira e registros. Precisa ser uma pasta só do Explorer |
| `-GrantAccess` | desligada | Dá ao serviço permissão de leitura e escrita em `-Files` |

Para mudar uma opção, execute `install` de novo com os valores novos. O usuário, as configurações e a Lixeira são mantidos.

### Como o serviço roda

- **Conta própria** (`NT SERVICE\KodeWebExplorer`), criada pelo Windows, sem senha e sem privilégios de administrador. Ela acessa as pastas liberadas para todos os usuários do computador, como a raiz de um segundo disco. Para pastas pessoais, use `-GrantAccess`.
- **Unidades de rede mapeadas** (`Z:`) não aparecem para serviços. Use o caminho completo, como `\\servidor\pasta`.
- **Pasta de dados** acessível só para administradores e para o serviço, porque guarda a senha e a chave de criptografia.
- **Terminal** começa como "Somente no próprio servidor". É possível mudar em **Opções › Ambiente**.
- **Atualizações** pelo botão das Opções do Explorer atualizam o Server inteiro, pela tarefa agendada (veja [Atualização](#atualização)).
- **Registros** ficam em `logs/`, na pasta de dados.

### Atenção

- **Lixeira em outro disco:** se `-Files` estiver em outra unidade, excluir um item copia o conteúdo para a pasta de dados. Com pastas grandes, isso demora e ocupa espaço no disco dos dados. Nesse caso, prefira `-DataDir` na mesma unidade dos arquivos, mas **fora** da pasta mostrada pelo Explorer.
- **Acesso de fora de casa:** não abra a porta no roteador. Use o Tailscale ou outro túnel.

## Linux

Requisitos: systemd, `curl` e x64 ou arm64. O PHP e o servidor web vêm no pacote.

O GitHub Actions gera `kodeweb-explorer-server-<versão>-linux-x64.tar.gz` e `-linux-arm64.tar.gz` e os publica na release junto do instalador do Windows.

```bash
tar -xzf kodeweb-explorer-server-*-linux-x64.tar.gz
cd kodeweb-explorer-server
sudo ./server.sh install --files /srv/arquivos
```

| Opção | Para quê |
|---|---|
| `--files` | Pasta que o Explorer mostra |
| `--port` | Porta, 8082 por padrão |
| `--local-only` | Aceita acesso só deste computador (o Tailscale Serve e outros túneis continuam funcionando) |
| `--user` | Usuário do serviço. Por padrão, `kodeweb-explorer`, criado pela instalação, sem login. Para mostrar uma pasta pessoal, use o seu usuário |
| `--data` | Pasta de dados, `/var/lib/kodeweb-explorer` por padrão |
| `--no-auto-update` | Desliga a atualização automática (o botão Atualizar do Explorer continua funcionando) |

Outros comandos: `sudo ./server.sh uninstall`, `start`, `stop`, `restart`, `status` e `./server.sh run --files <pasta>`, que roda no terminal sem instalar.

- O programa fica em `/opt/kodeweb-explorer-server` (só o root grava), as respostas da instalação em `/etc/kodeweb-explorer-server` e os dados em `/var/lib/kodeweb-explorer` (só o usuário do serviço acessa).
- **Atualização:** o `kodeweb-explorer-update.timer` roda o `update.sh` como root todo dia às 3h30 (com até 1 hora de espera aleatória) e 10 minutos depois de ligar. O botão Atualizar do Explorer cria o arquivo `update-request` na pasta de dados, e o `kodeweb-explorer-update.path` inicia a mesma atualização. O pacote novo é conferido pelo SHA-256 do GitHub; a versão anterior fica em `/opt/kodeweb-explorer-server.previous` e volta se a nova não responder. O resultado fica em `server-update.json` e o registro em `logs/update.log`, na pasta de dados.
- **Registros do serviço:** `journalctl -u kodeweb-explorer`.
- Com o `ufw` ativo, libere a porta: `sudo ufw allow 8082/tcp`.

## Licença

MIT. Criado e mantido por [Laralabs](https://laralabs.dev).
