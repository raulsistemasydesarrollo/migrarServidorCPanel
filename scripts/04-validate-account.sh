#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# 04-validate-account.sh
# -----------------------------------------------------------------------------
# OBJETIVO
#   Ejecutar evidencias rápidas y NO DESTRUCTIVAS tras transferir una cuenta.
#   No prueba credenciales de correo ni modifica DNS, archivos o bases de datos.
#
# ENTRADAS
#   $1 migration.env, $2 usuario cPanel, $3 dominio principal que se desea probar.
#
# QUÉ NO SUSTITUYE
#   Es imprescindible hacer pruebas funcionales con un buzón real (IMAP y SMTP
#   autenticado), recepción desde Internet, envío a Internet y aplicación/BD.
# -----------------------------------------------------------------------------
set -Eeuo pipefail
cfg=${1:?"Uso: $0 env usuario dominio"}; user=${2:?}; domain=${3:?}
source "$cfg"
: "${DEST_PRIMARY_IP:?}"

echo "== Cuenta =="
# accountsummary confirma que la cuenta existe en este WHM y muestra si quedó
# suspendida. Se filtra la salida para evitar un volcado de datos innecesario.
whmapi1 accountsummary user="$user" | egrep 'user:|domain:|ip:|suspended:' || true
echo "== DNS autoritativo/local =="
# dumpzone muestra la zona que conoce el destino. No garantiza que sea la zona
# publicada en Internet si los NS son externos; por eso debe contrastarse fuera.
whmapi1 dumpzone domain="$domain" | egrep 'name:|record:|address:|exchange:' || true
echo "== HTTP contra la IP destino (Host correcto) =="
# --resolve evita depender de la propagación DNS y manda el encabezado Host/SNI
# correcto contra la IP nueva. -k se usa sólo para obtener la cabecera HTTPS aun
# si el certificado todavía no es válido para esa ruta; no es validación de TLS.
curl --connect-timeout 10 -sS -I --resolve "${domain}:80:${DEST_PRIMARY_IP}" "http://${domain}/" | head -n 5
curl --connect-timeout 10 -ksS -I --resolve "${domain}:443:${DEST_PRIMARY_IP}" "https://${domain}/" | head -n 5
echo "== Correo local =="
# Sólo comprueba que hay índices de buzones Maildir; no revela mensajes ni intenta
# autenticarse. Un resultado 0 debe investigarse antes de declarar éxito.
[[ -d "/home/${user}/mail" ]] && find "/home/${user}/mail" -type f -name 'dovecot-uidlist' | wc -l || true
echo "== Colas Exim =="
# La cola debe revisarse tanto en origen como en destino durante la retención.
exim -bpc
echo "Complete manualmente: login IMAP 993 y envío autenticado 587 con un buzón real; recepción desde una red externa; aplicación/BD y cron."
