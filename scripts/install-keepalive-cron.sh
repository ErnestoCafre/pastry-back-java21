#!/usr/bin/env bash
#
# Instala, quita o muestra la entrada de crontab que corre keep-alive.sh cada
# 11 minutos dentro de la ventana horaria, desde esta maquina.
#
# Por que un cron local: Render rechaza en su borde los pings que salen de
# cron-job.org (503 en ~2s, sin despertar el servicio), pero acepta los que
# salen de una conexion residencial. Ver scripts/README.md.
#
# Uso:
#   scripts/install-keepalive-cron.sh            # instala (o reemplaza) la entrada
#   scripts/install-keepalive-cron.sh status     # muestra la entrada y el ultimo log
#   scripts/install-keepalive-cron.sh uninstall  # quita la entrada
#
# Notas:
#   - cron usa la zona horaria de la maquina. "9-23,0" son las 09:00-00:59 si la
#     maquina esta en hora argentina; si no, keep-alive.sh igual descarta los
#     pings fuera de su ventana (KEEPALIVE_TZ), pero habra horas sin cubrir.
#   - flock -n evita que se superpongan dos ejecuciones: el peor caso de
#     keep-alive.sh son 300s, por debajo de los 11 min entre pings.
#   - "*/11" corre en los minutos 0, 11, 22, 33, 44 y 55: el hueco maximo entre
#     pings es de 11 minutos (al cambiar de hora es de 5), 4 min bajo el corte.
#   - Solo funciona mientras esta maquina este encendida y sin suspender.
#   - Variables opcionales: KEEPALIVE_SCHEDULE, KEEPALIVE_URL.

set -euo pipefail

MARKER="# malva-keepalive"
SCHEDULE="${KEEPALIVE_SCHEDULE:-*/11 9-23,0 * * *}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SCRIPT_DIR/keep-alive.sh"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/malva"
LOG="$STATE_DIR/keepalive.log"
LOCK="$STATE_DIR/keepalive.lock"

# cron corre con un PATH minimo: se resuelven rutas absolutas ahora.
BASH_BIN="$(command -v bash)"
FLOCK="$(command -v flock)" || { echo "flock no encontrado" >&2; exit 1; }
command -v crontab >/dev/null || { echo "crontab no encontrado (instalar cronie)" >&2; exit 1; }

current_crontab() {
    crontab -l 2>/dev/null || true
}

without_entry() {
    current_crontab | grep -vF "$MARKER" || true
}

build_entry() {
    local env_prefix=""
    if [[ -n "${KEEPALIVE_URL:-}" ]]; then
        env_prefix="KEEPALIVE_URL='$KEEPALIVE_URL' "
    fi
    printf '%s %s"%s" -n "%s" "%s" "%s" >> "%s" 2>&1 %s\n' \
        "$SCHEDULE" "$env_prefix" "$FLOCK" "$LOCK" "$BASH_BIN" "$SCRIPT" "$LOG" "$MARKER"
}

install() {
    if [[ "$SCHEDULE" == *%* ]]; then
        echo "KEEPALIVE_SCHEDULE no puede contener '%' (cron lo interpreta)" >&2
        exit 1
    fi
    local tz
    tz="$(timedatectl show -p Timezone --value 2>/dev/null || echo desconocida)"
    if [[ "$tz" != "America/Argentina/"* ]]; then
        echo "AVISO: la maquina esta en '$tz', no en hora argentina." >&2
        echo "       Las horas de '$SCHEDULE' se leen en '$tz'." >&2
    fi
    mkdir -p "$STATE_DIR"
    { without_entry; build_entry; } | crontab -
    echo "Entrada instalada:"
    current_crontab | grep -F "$MARKER"
    echo "Log: $LOG"
}

uninstall() {
    without_entry | crontab -
    echo "Entrada de keep-alive eliminada."
}

status() {
    if current_crontab | grep -qF "$MARKER"; then
        echo "Entrada activa:"
        current_crontab | grep -F "$MARKER"
    else
        echo "No hay entrada de keep-alive instalada."
    fi
    if command -v systemctl >/dev/null; then
        echo "Servicio cron: $(systemctl is-active crond 2>/dev/null || systemctl is-active cron 2>/dev/null || echo desconocido)"
    fi
    if [[ -f "$LOG" ]]; then
        echo "Ultimas lineas de $LOG:"
        tail -n 5 "$LOG"
    fi
}

case "${1:-install}" in
    install) install ;;
    uninstall) uninstall ;;
    status) status ;;
    *) echo "Uso: $0 [install|status|uninstall]" >&2; exit 2 ;;
esac
