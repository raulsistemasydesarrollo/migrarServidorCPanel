#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# 01-inventory-source.sh
# -----------------------------------------------------------------------------
# OBJETIVO
#   Generar, desde el servidor DESTINO, un inventario de las cuentas cPanel que
#   viven en el servidor ORIGEN. No modifica ningún dato en ninguno de los dos
#   servidores; únicamente lee /var/cpanel/users y el tamaño de cada /home.
#
# POR QUÉ SE EJECUTA EN EL DESTINO
#   Así se valida desde el principio la conectividad SSH que utilizará el
#   Transfer Tool y los ficheros resultantes quedan junto a los demás artefactos
#   de la migración. Necesita acceso SSH como root al origen mediante clave.
#
# ENTRADA
#   $1: ruta del fichero migration.env. Debe definir SOURCE_HOST, SOURCE_LABEL,
#       SSH_IDENTITY y SSH_PORT; EXCLUDE_USERS es opcional.
#
# SALIDAS LOCALES (EN EL DESTINO)
#   output/inventory-<origen>.tsv    Inventario tabulado completo.
#   output/accounts-<origen>.txt     Lista editable usada por el script 03.
#
# SEGURIDAD
#   No transmite ni almacena contraseñas. La clave privada se utiliza sólo por
#   SSH y el umask 077 restringe los ficheros nuevos al usuario root.
# -----------------------------------------------------------------------------
set -Eeuo pipefail
# -E propaga ERR a funciones/subshells; -e aborta ante error; -u evita variables
# no definidas; pipefail hace que una tubería falle si falla cualquiera de sus
# componentes. Son guardas para no crear listas incompletas sin advertirlo.
umask 077

cfg=${1:?"Uso: $0 /ruta/migration.env"} # Abortará si no se recibió el fichero.
# El fichero lo aporta el operador y por eso ShellCheck no puede localizarlo.
# shellcheck source=/dev/null
source "$cfg"
# La expansión : ${VAR:?} no hace nada si VAR existe; si falta, detiene el
# script antes de intentar una conexión con una configuración ambigua.
: "${SOURCE_HOST:?}" "${SOURCE_LABEL:?}" "${SSH_IDENTITY:?}" "${SSH_PORT:?}"

# -p permite repetir la ejecución: crea output sólo si aún no existe.
mkdir -p output
# Opciones SSH comunes. BatchMode impide que el script se quede esperando una
# contraseña. accept-new registra por primera vez la clave de host, pero rechaza
# que cambie después (un cambio inesperado debe investigarse, no aceptarse).
ssh_opts=(-i "$SSH_IDENTITY" -p "$SSH_PORT" -o BatchMode=yes -o StrictHostKeyChecking=accept-new)
remote="root@${SOURCE_HOST}"

# El texto entre REMOTE se ejecuta en el origen. Su salida estándar se guarda en
# un TSV local; cualquier error SSH hará fallar el script gracias a set -e.
ssh "${ssh_opts[@]}" "$remote" 'bash -s' > "output/inventory-${SOURCE_LABEL}.tsv" <<'REMOTE'
set -Eeuo pipefail
# Cabecera que permite abrir el resultado fácilmente con Excel o LibreOffice.
printf 'user\towner\tprimary_domain\tdisk_used_mb\tplan\tsuspended\n'
# Cada fichero /var/cpanel/users/<usuario> representa una cuenta cPanel.
for f in /var/cpanel/users/*; do
  [ -f "$f" ] || continue
  u=${f##*/}
# Extraemos campos concretos; awk devuelve el primer valor y deja vacío el campo
# si la cuenta no lo define. No se interpreta ni se modifica la configuración.
  domain=$(awk -F= '$1=="DNS"{print $2; exit}' "$f")
  owner=$(awk -F= '$1=="OWNER"{print $2; exit}' "$f")
  plan=$(awk -F= '$1=="PLAN"{print $2; exit}' "$f")
  suspended=$(awk -F= '$1=="SUSPENDED"{print $2; exit}' "$f")
  # du -sm calcula un tamaño aproximado en MB. Se ocultan sólo errores de
  # permisos/ficheros inexistentes para que una cuenta peculiar no corte todo el
  # inventario; el valor se convierte en 0 si no se pudo calcular.
  used=$(du -sm "/home/$u" 2>/dev/null | awk '{print $1}')
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$u" "$owner" "$domain" "${used:-0}" "$plan" "$suspended"
done
REMOTE

# A partir del TSV, crear una lista de nombres de cuenta, omitiendo la cabecera.
# Esta lista DEBE revisarse antes de usarla para transferir en producción.
awk -F '\t' 'NR>1 {print $1}' "output/inventory-${SOURCE_LABEL}.tsv" > "output/accounts-${SOURCE_LABEL}.txt"
if [[ -n ${EXCLUDE_USERS:-} ]]; then
# Convertir la lista de exclusión separada por espacios en una línea por usuario.
  tmp=$(mktemp)
  printf '%s\n' "$EXCLUDE_USERS" | tr ' ' '\n' | sed '/^$/d' > "$tmp"
  # -F compara texto literal; -x exige coincidencia de línea completa; -v elimina
  # coincidencias. grep devuelve 1 si no queda nada, lo cual no es un error aquí.
  grep -Fvx -f "$tmp" "output/accounts-${SOURCE_LABEL}.txt" > "output/accounts-${SOURCE_LABEL}.txt.new" || true
  mv "output/accounts-${SOURCE_LABEL}.txt.new" "output/accounts-${SOURCE_LABEL}.txt"
  rm -f "$tmp"
fi

echo "Inventario: output/inventory-${SOURCE_LABEL}.tsv"
echo "Lista revisable: output/accounts-${SOURCE_LABEL}.txt"
