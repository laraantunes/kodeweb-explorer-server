#!/usr/bin/env bash
# KodeWeb Explorer Server no Linux (systemd).
#
#   sudo ./server.sh install --files /srv/arquivos [--port 8082] [--local-only] [--user nome] [--no-auto-update]
#       Copia o programa para /opt/kodeweb-explorer-server, cria o serviço e a atualização automática.
#       Repetir o comando atualiza a configuração e mantém os dados.
#   sudo ./server.sh install --reuse     Reinstala com as respostas da instalação anterior (usado pelo update.sh)
#   sudo ./server.sh uninstall           Remove o serviço e o programa. Os dados e os seus arquivos continuam no disco.
#   sudo ./server.sh start|stop|restart|status
#   ./server.sh run --files DIR [--port N] [--data DIR]   Roda neste terminal, sem instalar (Ctrl+C encerra).
set -euo pipefail

NAME=kodeweb-explorer
ROOT=/opt/kodeweb-explorer-server
CONF_DIR=/etc/kodeweb-explorer-server
CONF=$CONF_DIR/install.conf
SERVICE=$NAME.service
UPDATE_SERVICE=$NAME-update.service
UPDATE_TIMER=$NAME-update.timer
UPDATE_PATH=$NAME-update.path
UNIT_DIR=/etc/systemd/system
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)

FILES=''
PORT=8082
LOCAL_ONLY=0
SVC_USER=$NAME
AUTO_UPDATE=1
DATA_DIR=/var/lib/$NAME
REUSE=0

die() { echo "ERRO: $*" >&2; exit 1; }
warn() { echo "AVISO: $*" >&2; }

usage() { sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --files) FILES=${2:-}; shift 2 ;;
            --port) PORT=${2:-}; shift 2 ;;
            --local-only) LOCAL_ONLY=1; shift ;;
            --user) SVC_USER=${2:-}; shift 2 ;;
            --data) DATA_DIR=${2:-}; shift 2 ;;
            --no-auto-update) AUTO_UPDATE=0; shift ;;
            --reuse) REUSE=1; shift ;;
            -h|--help) usage 0 ;;
            *) die "Opção desconhecida: $1 (veja ./server.sh --help)" ;;
        esac
    done
}

require_root() { [ "$(id -u)" -eq 0 ] || die 'Execute com sudo.'; }
require_systemd() { [ -d /run/systemd/system ] || die 'Este sistema não usa o systemd. Use ./server.sh run ou o Docker.'; }

check_package() {
    [ -x "$SRC/runtime/frankenphp" ] || die "Arquivo não encontrado: $SRC/runtime/frankenphp. Gere o pacote com: npm run build -- --platform linux-x64"
    [ -f "$SRC/app/index.php" ] || die "Arquivo não encontrado: $SRC/app/index.php"
}

check_port() {
    case "$PORT" in ''|*[!0-9]*) die "Porta inválida: $PORT" ;; esac
    [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "Informe uma porta entre 1 e 65535."
    if command -v ss >/dev/null 2>&1 && ss -Hltn "sport = :$PORT" 2>/dev/null | grep -q .; then
        die "A porta $PORT já está em uso. Escolha outra com --port."
    fi
}

resolve_files() {
    [ -n "$FILES" ] || die 'Informe a pasta dos arquivos com --files. Exemplo: --files /srv/arquivos'
    [ -d "$FILES" ] || die "Pasta não encontrada: $FILES"
    FILES=$(cd "$FILES" && pwd -P)
    case "$FILES" in *[\"$'\n']*) die "Este caminho tem um caractere que não é aceito: $FILES" ;; esac
}

check_data_dir() {
    case "$DATA_DIR" in /*) ;; *) die "Use um caminho completo em --data: $DATA_DIR" ;; esac
    [ "$DATA_DIR" != "$FILES" ] && [ "$DATA_DIR" != / ] || die "Escolha uma pasta só para os dados em --data, diferente da pasta dos arquivos."
    if [ -d "$DATA_DIR" ] && [ -n "$(ls -A "$DATA_DIR" 2>/dev/null)" ] && [ ! -f "$DATA_DIR/.env" ]; then
        die "A pasta de dados já existe e tem outros arquivos: $DATA_DIR. Escolha outra com --data."
    fi
}

load_previous() {
    [ -f "$CONF" ] || die "Não há instalação anterior ($CONF). Informe --files."
    # shellcheck disable=SC1090
    . "$CONF"
}

ensure_user() {
    if ! id -u "$SVC_USER" >/dev/null 2>&1; then
        [ "$SVC_USER" = "$NAME" ] || die "Usuário não encontrado: $SVC_USER"
        useradd --system --home-dir "$DATA_DIR" --no-create-home --shell /usr/sbin/nologin "$SVC_USER"
    fi
    SVC_GROUP=$(id -gn "$SVC_USER")
}

# Troca a pasta do programa inteira de uma vez; a anterior fica em $ROOT.previous até a próxima instalação
install_program() {
    [ "$SRC" = "$ROOT" ] && return
    rm -rf "$ROOT.new"
    cp -a "$SRC" "$ROOT.new"
    chown -R root:root "$ROOT.new"
    chmod -R u+rwX,go+rX,go-w "$ROOT.new"
    rm -rf "$ROOT.previous"
    [ -d "$ROOT" ] && mv "$ROOT" "$ROOT.previous"
    mv "$ROOT.new" "$ROOT"
}

write_config() {
    mkdir -p "$CONF_DIR"
    {
        echo "# Respostas da instalação (lidas por server.sh install --reuse e pelo update.sh)"
        printf 'FILES=%q\nPORT=%q\nLOCAL_ONLY=%q\nSVC_USER=%q\nAUTO_UPDATE=%q\nDATA_DIR=%q\n' \
            "$FILES" "$PORT" "$LOCAL_ONLY" "$SVC_USER" "$AUTO_UPDATE" "$DATA_DIR"
    } > "$CONF"
    local bind=0.0.0.0
    [ "$LOCAL_ONLY" = 1 ] && bind=127.0.0.1
    cat > "$CONF_DIR/server.env" <<EOF
KWX_PORT=$PORT
KWX_BIND=$bind
KWX_APP=$ROOT/app
KODEWEB_EXPLORER_DATA_DIR=$DATA_DIR
KWX_SERVER_ROOT=$ROOT
PHPRC=$CONF_DIR
PHP_INI_SCAN_DIR=
TMPDIR=$DATA_DIR/tmp
XDG_DATA_HOME=$DATA_DIR/caddy
XDG_CONFIG_HOME=$DATA_DIR/caddy
EOF
    write_php_ini "$CONF_DIR"
    chmod 644 "$CONF" "$CONF_DIR/server.env" "$CONF_DIR/php.ini"
}

# O FrankenPHP do Linux já traz as extensões: as linhas do Windows saem do php.ini
write_php_ini() {
    grep -vE '^[[:space:]]*(extension_dir|extension)[[:space:]]*=|^; Windows only' "$ROOT/config/php.ini" > "$1/php.ini"
}

init_data() {
    mkdir -p "$DATA_DIR" "$DATA_DIR/tmp" "$DATA_DIR/logs" "$DATA_DIR/caddy"
    # Primeira execução: pasta sugerida e terminal só neste computador. Depois, valem as Opções do Explorer.
    if [ ! -f "$DATA_DIR/.env" ]; then
        printf 'LOCAL_ENV="0"\nWORKSPACE_PATH="%s"\nTERMINAL_MODE="local"\n' "$FILES" > "$DATA_DIR/.env"
    fi
    chown -R "$SVC_USER:$SVC_GROUP" "$DATA_DIR"
    # A pasta guarda a senha e a chave de criptografia
    chmod 700 "$DATA_DIR"
}

write_units() {
    cat > "$UNIT_DIR/$SERVICE" <<EOF
[Unit]
Description=KodeWeb Explorer Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$SVC_USER
Group=$SVC_GROUP
EnvironmentFile=$CONF_DIR/server.env
WorkingDirectory=$ROOT/runtime
ExecStart=$ROOT/runtime/frankenphp run --config $ROOT/config/Caddyfile
Restart=on-failure
RestartSec=10
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    cat > "$UNIT_DIR/$UPDATE_SERVICE" <<EOF
[Unit]
Description=Atualização do KodeWeb Explorer Server
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$ROOT/update.sh
TimeoutStartSec=1h
EOF
    # Todo dia de madrugada (com até 1 hora de espera aleatória) e 10 minutos depois de ligar
    cat > "$UNIT_DIR/$UPDATE_TIMER" <<EOF
[Unit]
Description=Atualização automática do KodeWeb Explorer Server

[Timer]
OnCalendar=*-*-* 03:30:00
RandomizedDelaySec=1h
OnBootSec=10min
Persistent=true

[Install]
WantedBy=timers.target
EOF
    # O botão Atualizar do Explorer cria este arquivo; o serviço não tem permissão para mais nada
    cat > "$UNIT_DIR/$UPDATE_PATH" <<EOF
[Unit]
Description=Atualização do KodeWeb Explorer Server pedida pelo Explorer

[Path]
PathExists=$DATA_DIR/update-request
Unit=$UPDATE_SERVICE

[Install]
WantedBy=multi-user.target
EOF
}

wait_server() {
    local i
    for i in $(seq 1 40); do
        if curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:$PORT/login.php" 2>/dev/null; then return 0; fi
        sleep 0.5
    done
    return 1
}

show_addresses() {
    echo
    echo "  Neste computador:  http://localhost:$PORT"
    if [ "$LOCAL_ONLY" != 1 ]; then
        local ip
        for ip in $(hostname -I 2>/dev/null); do
            case "$ip" in 127.*|169.254.*|*:*) ;; *) echo "  Na rede:  http://$ip:$PORT" ;; esac
        done
    fi
    echo
}

do_install() {
    require_root
    require_systemd
    command -v curl >/dev/null 2>&1 || die 'Instale o curl e execute de novo.'
    check_package
    if [ "$REUSE" = 1 ]; then load_previous; fi
    resolve_files
    check_data_dir
    ensure_user

    systemctl stop "$SERVICE" 2>/dev/null || true
    check_port
    install_program
    write_config
    init_data
    write_units
    systemctl daemon-reload
    systemctl enable --now "$SERVICE" >/dev/null 2>&1
    wait_server || die "O serviço não respondeu. Veja: journalctl -u $SERVICE"

    systemctl enable --now "$UPDATE_PATH" >/dev/null 2>&1
    if [ "$AUTO_UPDATE" = 1 ]; then
        systemctl enable --now "$UPDATE_TIMER" >/dev/null 2>&1
    else
        systemctl disable --now "$UPDATE_TIMER" >/dev/null 2>&1 || true
    fi

    echo 'KodeWeb Explorer Server instalado.'
    show_addresses
    [ -f "$DATA_DIR/auth.enc" ] || echo 'Abra o primeiro endereço para criar o usuário e a senha.'
    if ! runuser -u "$SVC_USER" -- test -w "$FILES" 2>/dev/null; then
        warn "O usuário $SVC_USER não pode gravar em $FILES. Dê permissão a ele ou instale com --user <seu usuário>."
    fi
    if [ "$LOCAL_ONLY" != 1 ] && command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        warn "O ufw está ativo. Para outros aparelhos acessarem: sudo ufw allow $PORT/tcp"
    fi
}

do_uninstall() {
    require_root
    local unit
    for unit in "$UPDATE_TIMER" "$UPDATE_PATH" "$SERVICE"; do
        systemctl disable --now "$unit" >/dev/null 2>&1 || true
    done
    [ -f "$CONF" ] && . "$CONF"
    rm -f "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$UPDATE_SERVICE" "$UNIT_DIR/$UPDATE_TIMER" "$UNIT_DIR/$UPDATE_PATH"
    systemctl daemon-reload
    rm -rf "$ROOT" "$ROOT.previous" "$ROOT.new" "$CONF_DIR"
    echo "Serviço removido. Os dados continuam em $DATA_DIR"
}

do_run() {
    check_package
    resolve_files
    [ "$DATA_DIR" = "/var/lib/$NAME" ] && DATA_DIR=$SRC/data
    check_data_dir
    check_port
    mkdir -p "$DATA_DIR/tmp" "$DATA_DIR/logs" "$DATA_DIR/caddy"
    [ -f "$DATA_DIR/.env" ] || printf 'LOCAL_ENV="0"\nWORKSPACE_PATH="%s"\nTERMINAL_MODE="local"\n' "$FILES" > "$DATA_DIR/.env"
    chmod 700 "$DATA_DIR"
    local ini; ini=$(mktemp -d)
    ROOT=$SRC write_php_ini "$ini"
    local bind=0.0.0.0
    [ "$LOCAL_ONLY" = 1 ] && bind=127.0.0.1
    echo "KodeWeb Explorer em http://localhost:$PORT (Ctrl+C encerra)"
    cd "$SRC/runtime"
    KWX_PORT=$PORT KWX_BIND=$bind KWX_APP=$SRC/app KODEWEB_EXPLORER_DATA_DIR=$DATA_DIR PHPRC=$ini PHP_INI_SCAN_DIR= \
        TMPDIR=$DATA_DIR/tmp XDG_DATA_HOME=$DATA_DIR/caddy XDG_CONFIG_HOME=$DATA_DIR/caddy \
        exec ./frankenphp run --config "$SRC/config/Caddyfile"
}

ACTION=${1:-}
[ $# -gt 0 ] && shift
parse_args "$@"
case "$ACTION" in
    install) do_install ;;
    uninstall) do_uninstall ;;
    run) do_run ;;
    start|stop|restart) require_root; systemctl "$ACTION" "$SERVICE" ;;
    status) systemctl --no-pager status "$SERVICE" || true ;;
    -h|--help|'') usage 0 ;;
    *) die "Ação desconhecida: $ACTION (veja ./server.sh --help)" ;;
esac
