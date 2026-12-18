#!/usr/bin/env bash
# Atualiza o KodeWeb Explorer Server pelo pacote da última release, sem perguntas.
#   1. Consulta a última release no GitHub e compara com a versão instalada (arquivo VERSION).
#   2. Baixa o pacote deste computador (x64 ou arm64) e confere o SHA-256 informado pelo GitHub.
#   3. Instala com as respostas da instalação anterior; a versão atual fica em /opt/kodeweb-explorer-server.previous.
#   4. Confere se o Explorer responde. Se não, volta para a versão anterior.
# O resultado fica em <dados>/server-update.json (lido pelo Explorer) e o registro em <dados>/logs/update.log.
#
#   sudo ./update.sh              atualiza se houver versão nova
#   ./update.sh --check           só verifica
#   sudo ./update.sh --tag v1.0.3-test.1   instala uma release específica (testes)
set -uo pipefail

# Roda de uma cópia: a instalação troca a pasta onde este arquivo está
if [ "${KWX_UPDATE_COPY:-}" != 1 ]; then
    copy=$(mktemp /tmp/kodeweb-explorer-update.XXXXXX)
    cp "${BASH_SOURCE[0]}" "$copy"
    KWX_UPDATE_COPY=1 KWX_UPDATE_SELF=$copy exec bash "$copy" "$@"
fi
trap 'rm -f "${KWX_UPDATE_SELF:-}"' EXIT

REPO=laraantunes/kodeweb-explorer-server
# Outro endereço da API do GitHub (testes com uma API falsa)
API=https://api.github.com
ROOT=/opt/kodeweb-explorer-server
CONF=/etc/kodeweb-explorer-server/install.conf
CHECK=0
TAG=''
while [ $# -gt 0 ]; do
    case "$1" in
        --check) CHECK=1; shift ;;
        --tag) TAG=${2:-}; shift 2 ;;
        --repo) REPO=${2:-}; shift 2 ;;
        --api) API=${2%/}; shift 2 ;;
        *) echo "Opção desconhecida: $1" >&2; exit 2 ;;
    esac
done

DATA_DIR=/var/lib/kodeweb-explorer
PORT=8082
# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"
LOGS_DIR=$DATA_DIR/logs
UPDATES_DIR=$DATA_DIR/updates
STATUS_FILE=$DATA_DIR/server-update.json
PHP=$ROOT/runtime/frankenphp

case "$(uname -m)" in
    x86_64|amd64) ARCH=linux-x64 ;;
    aarch64|arm64) ARCH=linux-arm64 ;;
    *) echo "Arquitetura não suportada: $(uname -m)" >&2; exit 1 ;;
esac

log() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') $*"
    echo "$line"
    if [ "$CHECK" = 0 ]; then mkdir -p "$LOGS_DIR"; echo "$line" >> "$LOGS_DIR/update.log"; fi
}

installed_version() { if [ -f "$ROOT/VERSION" ]; then tr -d '[:space:]' < "$ROOT/VERSION"; else echo 0.0.0; fi; }

json_str() {
    local s=$1
    s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/ }; s=${s//$'\r'/}; s=${s//$'\t'/ }
    printf '"%s"' "$s"
}

# write_status estado [chave valor]... (rolled_back vai como booleano)
write_status() {
    local json="{\"state\":$(json_str "$1")" key val
    shift
    while [ $# -ge 2 ]; do
        key=$1 val=$2; shift 2
        if [ "$key" = rolled_back ]; then json+=",\"$key\":$val"; else json+=",\"$key\":$(json_str "$val")"; fi
    done
    json+=",\"at\":\"$(date -u '+%Y-%m-%dT%H:%M:%SZ')\",\"installed\":$(json_str "$(installed_version)")}"
    mkdir -p "$DATA_DIR"
    printf '%s' "$json" > "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"
    # O Explorer roda com o usuário do serviço e precisa ler o arquivo
    [ -n "${SVC_USER:-}" ] && chown "$SVC_USER" "$STATUS_FILE" 2>/dev/null
    return 0
}

# "v1.2.3" ou "1.2.3-test.1" viram 001002003 (o sufixo não conta na comparação)
version_key() {
    local v=${1#v}; v=${v%%-*}
    local a b c
    IFS=. read -r a b c <<< "$v"
    printf '%03d%03d%03d' "$((10#${a:-0}))" "$((10#${b:-0}))" "$((10#${c:-0}))"
}

# Lê a release no GitHub: define REL_TAG, REL_VERSION, REL_URL, REL_NAME e REL_SHA
get_release() {
    local url body code
    if [ -n "$1" ]; then url="$API/repos/$REPO/releases/tags/$1"; else url="$API/repos/$REPO/releases/latest"; fi
    body=$(mktemp)
    code=$(curl -sS -L -o "$body" -w '%{http_code}' --max-time 30 \
        -H 'User-Agent: KodeWebExplorerServer-Updater' -H 'Accept: application/vnd.github+json' "$url") || code=0
    case "$code" in
        200) ;;
        404) rm -f "$body"; if [ -n "$1" ]; then FAIL="A release $1 não existe no GitHub."; else FAIL='Nenhuma release publicada no GitHub.'; fi; return 1 ;;
        403|429) rm -f "$body"; FAIL='O GitHub limitou as consultas deste endereço por enquanto. A próxima tentativa sai mais tarde.'; return 1 ;;
        *) rm -f "$body"; FAIL="Sem acesso ao GitHub (HTTP $code)."; return 1 ;;
    esac
    # O PHP do próprio Server lê o JSON (jq nem sempre está instalado)
    local fields script
    script=$(mktemp --suffix=.php)
    cat > "$script" <<'PHP'
<?php
$r = json_decode(file_get_contents($argv[1]), true) ?: [];
foreach ($r['assets'] ?? [] as $a) {
    if (preg_match('/^kodeweb-explorer-server-.+-' . preg_quote($argv[2], '/') . '\.tar\.gz$/', $a['name'] ?? '')) {
        $d = preg_match('/^sha256:([0-9a-f]{64})$/', $a['digest'] ?? '', $m) ? $m[1] : '';
        echo $r['tag_name'] ?? '', "\t", $a['browser_download_url'], "\t", $a['name'], "\t", $d;
        exit;
    }
}
echo $r['tag_name'] ?? '';
PHP
    fields=$("$PHP" php-cli "$script" "$body" "$ARCH" 2>/dev/null)
    rm -f "$script"
    rm -f "$body"
    IFS=$'\t' read -r REL_TAG REL_URL REL_NAME REL_SHA <<< "$fields"
    REL_VERSION=${REL_TAG#v}
    [ -n "$REL_TAG" ] || { FAIL='Resposta inesperada do GitHub.'; return 1; }
    [ -n "$REL_URL" ] || { FAIL="A release $REL_TAG não tem o pacote para $ARCH."; return 1; }
    [ -n "$REL_SHA" ] || { FAIL="O GitHub não informou o SHA-256 do pacote da release $REL_TAG."; return 1; }
    return 0
}

# Baixa (ou reaproveita) o pacote e confere o hash; define PKG_FILE
get_package() {
    mkdir -p "$UPDATES_DIR"
    PKG_FILE=$UPDATES_DIR/$REL_NAME
    if [ -f "$PKG_FILE" ] && [ "$(sha256sum "$PKG_FILE" | cut -d' ' -f1)" = "$REL_SHA" ]; then return 0; fi
    rm -f "$PKG_FILE" "$PKG_FILE.part"
    if ! curl -fsSL --max-time 600 -H 'User-Agent: KodeWebExplorerServer-Updater' -o "$PKG_FILE.part" "$REL_URL"; then
        rm -f "$PKG_FILE.part"; FAIL="Não foi possível baixar o pacote de $REL_TAG."; return 1
    fi
    if [ "$(sha256sum "$PKG_FILE.part" | cut -d' ' -f1)" != "$REL_SHA" ]; then
        rm -f "$PKG_FILE.part"; FAIL="O pacote baixado de $REL_TAG não confere com o SHA-256 do GitHub."; return 1
    fi
    mv "$PKG_FILE.part" "$PKG_FILE"
}

# Instala um pacote .tar.gz com as respostas da instalação anterior
install_package() {
    local stage=$UPDATES_DIR/stage
    rm -rf "$stage"; mkdir -p "$stage"
    tar -xzf "$1" -C "$stage" || { FAIL='O pacote está corrompido.'; return 1; }
    log "Instalando $2..."
    "$stage/kodeweb-explorer-server/server.sh" install --reuse >> "$LOGS_DIR/setup-$2.log" 2>&1
    local code=$?
    rm -rf "$stage"
    log "Instalação terminou com o código $code."
    return $code
}

test_server() {
    local i
    for i in $(seq 1 60); do
        if [ "$(installed_version)" = "$1" ] && curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:$PORT/login.php" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    return 1
}

fail() {
    log "ERRO: $1"
    [ "$CHECK" = 0 ] && write_status failed latest "${REL_VERSION:-}" error "$1" rolled_back "${2:-false}"
    exit 1
}

# Só uma atualização por vez (timer e botão do Explorer ao mesmo tempo)
exec 9> /run/kodeweb-explorer-update.lock 2>/dev/null || exec 9> /tmp/kodeweb-explorer-update.lock
flock -n 9 || { echo 'Outra atualização já está em andamento.'; exit 0; }
# O pedido do botão Atualizar é atendido agora (senão o systemd iniciaria de novo)
rm -f "$DATA_DIR/update-request"

CURRENT=$(installed_version)
FAIL=''
get_release "$TAG" || fail "$FAIL"
NEWER=0
[ "$(version_key "$REL_VERSION")" \> "$(version_key "$CURRENT")" ] && NEWER=1

if [ "$CHECK" = 1 ]; then
    if [ "$NEWER" = 1 ]; then echo "Há uma versão nova: $REL_VERSION (instalada: $CURRENT)."; else echo "O Server está atualizado ($CURRENT)."; fi
    exit 0
fi
if [ "$NEWER" = 0 ] && [ -z "$TAG" ]; then
    log "O Server está atualizado ($CURRENT)."
    write_status current latest "$REL_VERSION"
    exit 0
fi

[ "$(id -u)" -eq 0 ] || fail 'A atualização precisa rodar como root (sudo) ou pelo serviço de atualização do Server.'
[ -f "$CONF" ] || fail 'O Server não está instalado. Use ./server.sh install.'
log "Atualizando de $CURRENT para $REL_VERSION."
write_status updating latest "$REL_VERSION"

get_package || fail "$FAIL"
NEW_PKG=$PKG_FILE
install_package "$NEW_PKG" "$REL_VERSION"
SETUP_CODE=$?

# A instalação recusou antes de trocar os arquivos (pasta sumiu, porta ocupada): a versão atual continua
if [ "$SETUP_CODE" -ne 0 ] && [ "$(installed_version)" = "$CURRENT" ]; then
    systemctl start kodeweb-explorer.service 2>/dev/null
    if test_server "$CURRENT"; then
        fail "a instalação de $REL_VERSION parou antes de trocar os arquivos (código $SETUP_CODE). Detalhes em logs/setup-$REL_VERSION.log"
    fi
fi

# Com a instalação falhando depois da troca, a versão nova já não respondeu (o server.sh esperou por ela)
if [ "$SETUP_CODE" -eq 0 ] && test_server "$REL_VERSION"; then
    log "Server atualizado para $REL_VERSION."
    write_status updated latest "$REL_VERSION" from "$CURRENT"
    # Fica só o pacote da versão instalada
    find "$UPDATES_DIR" -maxdepth 1 -name '*.tar.gz' ! -name "$(basename "$NEW_PKG")" -delete 2>/dev/null
    exit 0
fi

REASON="a versão $REL_VERSION não respondeu na porta $PORT depois de instalada"
log "ERRO: $REASON."
ROLLED_BACK=false
if [ -x "$ROOT.previous/server.sh" ] && [ "$(tr -d '[:space:]' < "$ROOT.previous/VERSION" 2>/dev/null)" = "$CURRENT" ]; then
    log "Voltando para $CURRENT..."
    "$ROOT.previous/server.sh" install --reuse >> "$LOGS_DIR/setup-$CURRENT.log" 2>&1
    if test_server "$CURRENT"; then ROLLED_BACK=true; log "Voltou para $CURRENT."; else log "ERRO: a volta para $CURRENT também não respondeu."; fi
fi
fail "$REASON" "$ROLLED_BACK"
