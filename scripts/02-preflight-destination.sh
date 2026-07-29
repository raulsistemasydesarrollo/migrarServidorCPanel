#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# 02-preflight-destination.sh
# -----------------------------------------------------------------------------
# OBJETIVO
#   Ejecutar controles técnicos mínimos ANTES de iniciar una migración. No
#   cambia la configuración: sólo comprueba binarios, DNS del hostname, SSH,
#   espacio en /home y una incompatibilidad conocida de MySQL.
#
# IMPORTANTE
#   Un resultado OK no sustituye la lista de comprobación del RUNBOOK. Por
#   ejemplo, no puede saber si el DNS autoritativo es externo ni verificar el
#   PTR, el SPF, las extensiones PHP o las reglas del proveedor de red.
# -----------------------------------------------------------------------------
set -Eeuo pipefail
cfg=${1:?"Uso: $0 /ruta/migration.env"}; source "$cfg"
: "${SOURCE_HOST:?}" "${SOURCE_PRIMARY_IP:?}" "${DEST_PRIMARY_IP:?}" "${SSH_IDENTITY:?}" "${SSH_PORT:?}"

# Acumula fallos: no queremos terminar en el primer error porque al operador le
# resulta más útil recibir todos los controles pendientes en una única ejecución.
fail=0
check() { if "$@"; then printf 'OK   %s\n' "$*"; else printf 'FAIL %s\n' "$*" >&2; fail=1; fi; }
# Comprueba que el cliente de transferencia existe en el destino.
check test -x /usr/local/cpanel/scripts/transfer_accounts_as_root
# Live Transfer exige que el hostname del DESTINO resuelva correctamente.
check test -x /usr/local/cpanel/scripts/ensure_hostname_resolves
check /usr/local/cpanel/scripts/ensure_hostname_resolves
# Verifica que la clave privada se puede leer antes de abrir SSH.
check test -r "$SSH_IDENTITY"
# Confirma acceso sin interacción y que el origen dispone de pkgacct, usado por
# cPanel durante la transferencia. ConnectTimeout evita esperas largas.
check ssh -i "$SSH_IDENTITY" -p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=10 "root@${SOURCE_HOST}" 'test -x /usr/local/cpanel/scripts/pkgacct'
# skip-name-resolve rompe restauraciones de cPanel/MySQL; no debe estar activo.
check bash -c "! grep -q '^skip-name-resolve' /etc/my.cnf 2>/dev/null"
# Umbral conservador de 10 GB libres en /home. No sustituye el requisito real:
# hay que tener más de dos veces el tamaño de la cuenta más grande + 1 GB.
check bash -c "df -Pm /home | awk 'NR==2 {exit !(\$4 > 10240)}'"

echo
echo "IPs configuradas: origen=${SOURCE_PRIMARY_IP} destino=${DEST_PRIMARY_IP}"
echo "Revise firewall: 22/TCP destino→origen y 2087/TCP/53/80/443/25/465/587/110/143/993/995 hacia ambos."
echo "Revise manualmente: licencia, versión MySQL/MariaDB compatible, PHP/EA4, CloudLinux, backups, PTR/HELO y SPF."
# Devuelve 0 si todo está bien y 1 si uno o más controles fallaron, para que se
# pueda usar también desde un sistema de automatización.
exit "$fail"
