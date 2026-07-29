#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# 03-live-transfer-batch.sh
# -----------------------------------------------------------------------------
# OBJETIVO
#   Encolar la migración Live Transfer de una lista de cuentas cPanel desde el
#   ORIGEN al servidor donde se ejecuta el script (DESTINO).
#
# EFECTO EN PRODUCCIÓN — LEER ANTES DE USAR
#   Live Transfer copia cuenta, archivos, BDs y correo; cPanel actualiza DNS/MX
#   cuando corresponda, realiza una copia final de buzones y suspende la cuenta
#   del origen con mecanismos temporales de proxy/cola. Es un CAMBIO REAL.
#   No use este script para una primera prueba sin ventana aprobada.
#
# PROTECCIÓN CONTRA EJECUCIÓN ACCIDENTAL
#   Sólo continúa si migration.env declara I_HAVE_APPROVED_THE_CHANGE_WINDOW=YES.
#   No guarda contraseñas: cPanel usa la clave SSH indicada para autenticar root.
#
# LIMITACIONES
#   El script sólo ENCOLA trabajos. La finalización se controla en WHM → Review
#   Transfers and Restores. No reintente cuentas todavía en cola o ya terminadas.
# -----------------------------------------------------------------------------
set -Eeuo pipefail
umask 077
cfg=${1:?"Uso: $0 /ruta/migration.env fichero-cuentas"}; accounts=${2:?"Falta fichero de cuentas"}
source "$cfg"
: "${SOURCE_HOST:?}" "${SSH_IDENTITY:?}" "${SSH_PORT:?}" "${I_HAVE_APPROVED_THE_CHANGE_WINDOW:?}"
[[ $I_HAVE_APPROVED_THE_CHANGE_WINDOW == YES ]] || { echo 'Abortado: confirme la ventana en migration.env (I_HAVE_APPROVED_THE_CHANGE_WINDOW=YES).' >&2; exit 2; }
# Exige una lista no vacía, para no generar una ejecución aparentemente exitosa
# que no haya migrado ninguna cuenta.
[[ -s $accounts ]] || { echo "Lista vacía o inexistente: $accounts" >&2; exit 2; }

# Los logs quedan sólo accesibles por root debido a umask 077. tee permite ver
# el avance en pantalla y conservar la traza exacta para la ventana de cambio.
mkdir -p logs
stamp=$(date +%Y%m%d-%H%M%S)
log="logs/live-transfer-${SOURCE_LABEL}-${stamp}.log"
exec > >(tee -a "$log") 2>&1

echo "Inicio $(date -Is): origen=$SOURCE_HOST, lista=$accounts"
echo "ATENCIÓN: cada cuenta será suspendida/proxy en el origen cuando complete Live Transfer."
# Lee la lista literalmente: IFS= y -r evitan eliminar espacios o interpretar
# barras invertidas. Se admite una última línea sin salto final.
while IFS= read -r user || [[ -n $user ]]; do
  # Permite comentarios después de # y elimina espacios de los extremos.
  user=${user%%#*}; user=$(printf '%s' "$user" | xargs)
  [[ -z $user ]] && continue
  # Doble protección: aunque la cuenta reaparezca en la lista, no se encola si
  # está declarada como excluida en el fichero de configuración.
  if [[ " ${EXCLUDE_USERS:-} " == *" $user "* ]]; then echo "SKIP excluida: $user"; continue; fi
  echo "Encolando $user..."
  # --host y --user identifican el origen y la cuenta; --sshkey permite a cPanel
  # autenticarse como root sin exponer contraseñas. comm_transport=ssh fuerza el
  # transporte SSH y live_transfer=1 activa el flujo de menor interrupción.
  # El comando devuelve después de encolar: NO significa que la cuenta esté lista.
  /usr/local/cpanel/scripts/transfer_accounts_as_root \
    --host="$SOURCE_HOST" --user="$user" --sshkey="$SSH_IDENTITY" \
    --session="comm_transport=ssh" --enqueue="live_transfer=1"
  echo "Encolada $user. Compruebe Review Transfers antes de continuar el siguiente lote."
done < "$accounts"
echo "Finalizado $(date -Is). Log: $log"
