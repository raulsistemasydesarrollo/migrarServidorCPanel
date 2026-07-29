#!/usr/bin/env bash
# =============================================================================
# ASISTENTE INTERACTIVO DE MIGRACION CPANEL/WHM
# =============================================================================
#
# FINALIDAD
#   Este único script guía la migración de cuentas cPanel desde un servidor
#   origen hacia el servidor destino en el que se ejecuta. Reúne en un menú las
#   fases que antes estaban separadas: recogida de datos, preflight, inventario,
#   selección de cuentas, encolado de Live Transfer y comprobaciones básicas.
#
# DÓNDE EJECUTARLO
#   Siempre como root EN EL SERVIDOR DESTINO, y una vez para cada origen. Por
#   ejemplo, primero para origen1.abc.es en su destino y después para origen2.abc.es
#   en el suyo. Nunca mezcle cuentas de dos orígenes en la misma sesión.
#
# QUÉ HACE Y QUÉ NO HACE
#   - Las opciones de preflight e inventario son sólo de lectura.
#   - La opción "Encolar Live Transfer" SÍ modifica producción: cPanel copia la
#     cuenta, actualiza DNS/MX cuando aplica, repite buzones y suspende/proxy la
#     cuenta del origen. Por eso exige DOS confirmaciones explícitas.
#   - No cambia IPs del proveedor, DNS externo, registros PTR, SPF o licencias:
#     esas operaciones no se pueden automatizar de forma segura sin conocer el
#     proveedor y la arquitectura DNS de cada dominio.
#   - No elimina cuentas ni apaga el servidor origen. Debe conservarse activo al
#     menos 48 horas (recomendado 7 días para correo) tras cada transferencia.
#
# REQUISITOS
#   * cPanel/WHM instalado y licenciado en el destino.
#   * Clave SSH privada root del DESTINO autorizada para root en el ORIGEN.
#   * Conectividad destino -> origen por SSH; espacio libre suficiente en /home.
#   * TTL reducido, SPF con IP antigua+nueva y PTR/HELO/DKIM preparados antes de
#     iniciar la ventana de cambio. Véase RUNBOOK.md en este proyecto.
#
# SEGURIDAD DEL CÓDIGO
#   set -Eeuo pipefail hace que el script se detenga ante errores inesperados;
#   umask 077 hace privados los ficheros de inventario/log; nunca solicita ni
#   guarda una contraseña. Se emplea BatchMode para que SSH no pueda preguntar
#   una contraseña en mitad de una operación desatendida.
# =============================================================================

set -Eeuo pipefail
umask 077

# Directorio donde quedan los TSV, listas y logs de ESTA ejecución. Se define
# tras pedir el nombre del origen para no mezclar evidencias de ambos servidores.
WORKDIR=''
SOURCE_HOST=''
SOURCE_LABEL=''
SOURCE_IP=''
DEST_IP=''
SSH_IDENTITY=''
SSH_PORT='22'
INVENTORY_FILE=''
ACCOUNTS_FILE=''
LOG_FILE=''
# La transferencia queda bloqueada hasta ejecutar una auditoría de compatibilidad
# sin hallazgos críticos. Se reinicia en cada nueva ejecución del asistente.
COMPATIBILITY_AUDITED=0
COMPATIBILITY_OK=0
COMPAT_REPORT=''
COMPONENTS_REVIEWED=0

# -----------------------------------------------------------------------------
# Funciones de presentación y manejo de errores
# -----------------------------------------------------------------------------

# Imprime un título fácilmente distinguible en una consola durante una ventana.
title() {
  printf '\n==============================================================================\n%s\n==============================================================================\n' "$1"
}

# Mensajes informativos y de error. Los errores se mandan a stderr para que se
# vean aunque luego el operador redirija la salida normal a un fichero.
info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[AVISO] %s\n' "$*" >&2; }
error() { printf '[ERROR] %s\n' "$*" >&2; }

# Muestra el número de línea y el comando que falló. El trap no intenta revertir
# nada: una transferencia ya encolada debe tratarse desde WHM, no con acciones
# automáticas que puedan empeorar el estado.
on_error() {
  error "Error en la línea $1: $2"
  error "No se ha eliminado ni revertido ningún dato. Revise el mensaje anterior y el log: ${LOG_FILE:-sin log}."
}
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR

# Lee una respuesta. read -r impide que una barra invertida se interprete; el
# valor por defecto se usa únicamente si el operador pulsa Enter sin escribir.
ask() {
  local prompt=$1 default=${2:-} answer
  if [[ -n $default ]]; then
    read -r -p "$prompt [$default]: " answer
    printf '%s' "${answer:-$default}"
  else
    read -r -p "$prompt: " answer
    printf '%s' "$answer"
  fi
}

# Pregunta sí/no de forma consistente. La función no acepta texto ambiguo:
# evita que un Enter o un "ok" active accidentalmente una operación productiva.
confirm() {
  local prompt=$1 answer
  while true; do
    read -r -p "$prompt [s/N]: " answer
    case ${answer,,} in
      s|si|sí) return 0 ;;
      ''|n|no) return 1 ;;
      *) warn 'Responda s o n.' ;;
    esac
  done
}

# Comprueba que un nombre de usuario cPanel tenga una forma segura antes de usar
# su valor como argumento. No pretende validar todas las reglas de cPanel: sólo
# evita espacios, opciones que empiecen por guión y caracteres de shell.
valid_user() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]]; }

# Devuelve opciones SSH como array. Un array (en vez de una cadena) conserva
# correctamente rutas de clave que contengan espacios y evita expansión del shell.
ssh_options() {
  SSH_OPTS=(-i "$SSH_IDENTITY" -p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=12 -o StrictHostKeyChecking=accept-new)
}

# Muestra una guía antes de pedir ningún dato. No ejecuta ssh-keygen ni modifica
# el origen: el operador conserva control de la clave, de su passphrase y de la
# huella del servidor. Esto es especialmente importante en producción.
show_starting_guide() {
  title 'Antes de empezar: acceso SSH seguro y preparación obligatoria'
  cat <<'TEXT'
Este asistente se ejecuta en el servidor NUEVO (destino) como root. No continúe
si no tiene una ventana de cambio aprobada, backup restaurable y acceso de
consola al servidor antiguo (origen).

PASO A — Crear una clave SSH exclusiva EN EL DESTINO (una sola vez)
  1. Entre por consola/SSH al destino como root.
  2. Ejecute:
       install -d -m 700 /root/.ssh
       ssh-keygen -t ed25519 -f /root/.ssh/cpanel-migration -C "migracion-cpanel" 
     Elija una passphrase segura si habrá una persona presente. Si el asistente
     debe ejecutarse sin intervención, custodie la clave en un almacén seguro;
     nunca la copie al origen ni la añada a un repositorio Git.
  3. Muestre la clave PÚBLICA (termina en .pub):
       cat /root/.ssh/cpanel-migration.pub

PASO B — Autorizar solamente esa clave EN EL ORIGEN
  Método preferido, si root permite contraseña temporalmente:
       ssh-copy-id -i /root/.ssh/cpanel-migration.pub root@ORIGEN
  Método por consola del proveedor: añada exactamente el contenido de la clave
  .pub como una línea nueva en /root/.ssh/authorized_keys del ORIGEN y ejecute:
       chmod 700 /root/.ssh
       chmod 600 /root/.ssh/authorized_keys
  No sustituya ni borre otras claves ya presentes. Mantenga una sesión de consola
  abierta hasta verificar el acceso nuevo; así no perderá administración remota.

PASO C — Validar identidad y conexión antes del asistente
       ssh -i /root/.ssh/cpanel-migration -o BatchMode=yes root@ORIGEN \
         'hostname -f; /usr/local/cpanel/cpanel -V'
  Compruebe que el hostname y la versión devueltos corresponden al ORIGEN. Ante
  el primer acceso, compare la huella SSH con la que muestra la consola o el
  proveedor. Si la huella cambia inesperadamente, DETÉNGASE: podría ser un error
  de DNS, IP o un riesgo de seguridad.

PASO D — Preparar el servicio, antes de transferir una sola cuenta
  * TTL DNS de A/AAAA/MX/mail/webmail/autodiscover a 300 segundos, con antelación.
  * SPF autoriza IP antigua y nueva; PTR/rDNS y HELO del nuevo servidor correctos.
  * Firewall permite SSH entre servidores y web/correo público en ambos.
  * No ejecutar upcp, yum/dnf, reinicios ni cambios de configuración durante copia.
  * Mantener el ORIGEN activo como mínimo 48 h (recomendado 7 días para correo).

El menú no transferirá nada hasta superar la auditoría técnica y las confirmaciones
explícitas. Puede salir en cualquier momento con la opción 0.
TEXT
  read -r -p 'Cuando haya leído y completado lo anterior, pulse Enter para continuar...' _
}

# -----------------------------------------------------------------------------
# Recogida y validación de datos de la sesión
# -----------------------------------------------------------------------------
setup_session() {
  title 'Configuración de la sesión de migración'
  cat <<'TEXT'
Introduzca ahora los datos del ORIGEN. El destino es esta máquina. En cada
pregunta se explica qué dato introducir; si no lo conoce, cancele con Ctrl+C y
obtenga el dato antes de seguir. No se escribe ni se guarda ninguna contraseña.
TEXT

  while true; do
    printf '\nIndique el FQDN que ha comprobado en el PASO C (ejemplo: origen1.abc.es).\n'
    printf 'Use IP sólo si el DNS aún no resuelve; para producción se recomienda hostname.\n'
    SOURCE_HOST=$(ask 'Hostname o IP del servidor ORIGEN (ej.: origen1.abc.es)')
    [[ -n $SOURCE_HOST && $SOURCE_HOST != *' '* ]] && break
    warn 'Indique un hostname o IP sin espacios.'
  done
  while true; do
    printf '\nEsta etiqueta sólo nombra los ficheros locales; no cambia hostnames ni DNS.\n'
    SOURCE_LABEL=$(ask 'Etiqueta corta para ficheros y logs' "$SOURCE_HOST")
    # La etiqueta se usa en nombres de fichero; se restringe para no crear rutas.
    if [[ $SOURCE_LABEL =~ ^[A-Za-z0-9._-]+$ ]]; then break; fi
    warn 'Use sólo letras, números, punto, guión o guión bajo.'
  done
  printf '\nIntroduzca la IP pública actual del origen. Sirve para comprobar la política de IP; no se modifica.\n'
  SOURCE_IP=$(ask 'IP principal actual del ORIGEN (sólo para mostrar y revisar)')
  printf '\nIntroduzca la IP pública NUEVA/temporal del destino. Debe ser distinta de la del origen durante la copia.\n'
  DEST_IP=$(ask 'IP temporal/principal del DESTINO (esta máquina)')
  while true; do
    printf '\nIndique la ruta de la clave PRIVADA creada en el PASO A; no seleccione el fichero .pub.\n'
    SSH_IDENTITY=$(ask 'Ruta de la clave privada SSH de root' '/root/.ssh/cpanel-migration')
    [[ -r $SSH_IDENTITY ]] && break
    warn "No se puede leer $SSH_IDENTITY. Corrija la ruta o permisos."
  done
  while true; do
    printf '\nIntroduzca el puerto SSH del origen. Normalmente es 22; sólo cámbielo si lo verificó antes.\n'
    SSH_PORT=$(ask 'Puerto SSH del origen' '22')
    [[ $SSH_PORT =~ ^[0-9]{1,5}$ && $SSH_PORT -ge 1 && $SSH_PORT -le 65535 ]] && break
    warn 'El puerto debe ser un número entre 1 y 65535.'
  done

  # mkdir -p no borra ejecuciones anteriores. La marca temporal evita que dos
  # sesiones sobre el mismo origen compartan accidentalmente sus listas/logs.
  WORKDIR="/root/cpanel-migration-${SOURCE_LABEL}-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$WORKDIR"
  INVENTORY_FILE="$WORKDIR/inventory.tsv"
  ACCOUNTS_FILE="$WORKDIR/accounts-to-review.txt"
  LOG_FILE="$WORKDIR/wizard.log"
  COMPAT_REPORT="$WORKDIR/compatibility-report.txt"
  touch "$LOG_FILE"
  chmod 600 "$LOG_FILE"
  ssh_options
  info "Los ficheros de esta sesión se guardarán en: $WORKDIR"
}

# -----------------------------------------------------------------------------
# Auditoría de compatibilidad origen ↔ destino
# -----------------------------------------------------------------------------
# Esta auditoría es deliberadamente conservadora. Un "BLOQUEANTE" detiene el
# encolado: hay que alinear la plataforma o justificar técnicamente la excepción
# fuera del script. Los "AVISOS" no se pueden decidir automáticamente (por
# ejemplo, una extensión PHP que usa un solo cliente) y deben revisarse.

collect_snapshot() {
  local side=$1 output=$2
  # El bloque se puede ejecutar localmente o enviarse sin cambios al origen. Cada
  # dato usa el formato CLAVE|VALOR: sencillo de leer, estable y sin JSON extra.
  local collector
  collector=$(cat <<'COLLECTOR'
set -o pipefail
emit() { printf '%s|%s\n' "$1" "$2"; }
one_line() { tr '\n' ' ' | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//'; }
emit hostname "$(hostname -f 2>/dev/null || hostname)"
emit os "$(cat /etc/cloudlinux-release 2>/dev/null || cat /etc/redhat-release 2>/dev/null || . /etc/os-release 2>/dev/null && printf '%s %s' "$ID" "$VERSION_ID")"
emit kernel "$(uname -r)"
emit arch "$(uname -m)"
emit cpanel "$(/usr/local/cpanel/cpanel -V 2>/dev/null || true)"
emit whm "$(whmapi1 version 2>/dev/null | awk '/version:/{print $2; exit}')"
emit mysql "$(mysql --version 2>/dev/null || mariadb --version 2>/dev/null || true)"
emit perl "$(perl -e 'print $^V' 2>/dev/null || true)"
emit cloudlinux "$(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE}' lve-utils 2>/dev/null || true)"
emit selinux "$(getenforce 2>/dev/null || echo disabled-or-unavailable)"
emit home_avail_mb "$(df -Pm /home 2>/dev/null | awk 'NR==2{print $4}')"
emit root_avail_mb "$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}')"
emit memory_mb "$(awk '/MemTotal:/{print int($2/1024)}' /proc/meminfo)"
emit cpanel_accounts "$(find /var/cpanel/users -maxdepth 1 -type f 2>/dev/null | wc -l)"
emit update_processes "$(pgrep -af 'upcp|/usr/local/cpanel/scripts/upcp' 2>/dev/null | one_line || true)"
emit php_versions "$(for b in /opt/cpanel/ea-php*/root/usr/bin/php /opt/alt/php*/usr/bin/php; do [ -x "$b" ] && printf '%s=%s;' "${b#/opt/}" "$($b -r 'echo PHP_MAJOR_VERSION"."PHP_MINOR_VERSION;' 2>/dev/null)"; done)"
emit ea_packages "$(rpm -qa 2>/dev/null | grep -E '^(ea-apache24|ea-php|ea-nginx|ea-profiles-cpanel)' | sort | one_line || true)"
emit ea_package_names "$(rpm -qa --qf '%{NAME}\n' 2>/dev/null | grep -E '^(ea-apache24|ea-php|ea-nginx|ea-profiles-cpanel)' | sort | one_line || true)"
emit altphp_packages "$(rpm -qa 2>/dev/null | grep -E '^(alt-php|alt-php-config)' | sort | one_line || true)"
emit altphp_package_names "$(rpm -qa --qf '%{NAME}\n' 2>/dev/null | grep -E '^(alt-php|alt-php-config)' | sort | one_line || true)"
# /var/cpanel/apps contiene AppConfig de aplicaciones cPanel/WHM/Webmail. Es la
# fuente oficial para enumerar plugins registrados, incluidos muchos terceros.
emit appconfig_files "$(find /var/cpanel/apps -maxdepth 1 -type f -name '*.conf' -printf '%f;' 2>/dev/null | sort)"
# Inventario de componentes frecuentes en hosting. Sólo se recopilan nombres,
# nunca licencias, secretos ni configuraciones privadas. El patrón se amplía
# fácilmente si el proveedor usa otro producto.
emit thirdparty_rpms "$(rpm -qa --qf '%{NAME}\n' 2>/dev/null | grep -Ei '^(imunify|jetbackup|wp-toolkit|cpanel-wp-toolkit|comet|clamav|clamd|csf|lfd|cagefs|lvemanager|lve-utils|governor-mysql|redis|memcached|varnish|nginx|mod_security|modsec|kernelcare)' | sort | one_line || true)"
emit services "$(for s in cpanel httpd exim dovecot named pdns mariadb mysqld; do systemctl is-active "$s" 2>/dev/null | grep -qx active && printf '%s=active;' "$s"; done)"
emit listen_tcp "$(ss -lnt 2>/dev/null | awk 'NR>1 {print $4}' | one_line)"
COLLECTOR
)
  if [[ $side == local ]]; then
    # bash -c aísla el colector: evita que sus variables temporales se mezclen
    # con las variables de control del asistente.
    bash -c "$collector" > "$output"
  else
    ssh "${SSH_OPTS[@]}" "root@${SOURCE_HOST}" "bash -s" > "$output" <<< "$collector"
  fi
}

# Lee el primer valor para una clave de un snapshot. -F fuerza que el carácter |
# sea un separador literal, no una expresión regular.
snapshot_value() { awk -F '|' -v k="$2" '$1==k {sub(/^[^|]*\|/, ""); print; exit}' "$1"; }
version_major() { printf '%s' "$1" | grep -oE '[0-9]+' | head -n1 || true; }

# Normaliza salidas habituales de `mysql --version`, por ejemplo:
#   mysql  Ver 15.1 Distrib 10.11.11-MariaDB, for Linux
#   mysql  Ver 8.0.36 for Linux on x86_64
# El resultado ("MariaDB 10.11" o "MySQL 8.0") permite comparar el motor y la
# versión mayor.menor sin confundir la versión del cliente "Ver 15.1".
sql_family_version() {
  local raw=$1 version
  if [[ $raw == *MariaDB* ]]; then
    version=$(printf '%s' "$raw" | sed -nE 's/.*Distrib[[:space:]]+([0-9]+\.[0-9]+).*/\1/p')
    [[ -n $version ]] || version=$(printf '%s' "$raw" | grep -oE '[0-9]+\.[0-9]+' | tail -n1 || true)
    [[ -n $version ]] && printf 'MariaDB %s' "$version"
  elif [[ $raw == *MySQL* || $raw == mysql* ]]; then
    version=$(printf '%s' "$raw" | grep -oE '[0-9]+\.[0-9]+' | tail -n1 || true)
    [[ -n $version ]] && printf 'MySQL %s' "$version"
  fi
}

# Traduce una ausencia a instrucciones seguras. No se ejecuta instalación alguna
# porque cada producto exige licencia, repositorio y versión compatibles con el
# SO/cPanel del destino. Copiar sus ficheros desde el origen no es una migración
# válida y puede romper cPanel o dejar servicios sin licencia.
component_guidance() {
  local name=${1,,}
  case $name in
    *imunify*) printf '%s' 'Imunify: obtenga licencia/repositorio del proveedor, instale la edición compatible con el SO destino siguiendo la guía oficial de Imunify y después importe/reconfigure políticas desde su consola. No copie /etc/imunify360 ni claves a ciegas.' ;;
    *jetbackup*) printf '%s' 'JetBackup: instale la misma generación compatible desde el repositorio oficial y active su licencia. Configure el destino de backups y pruebe una restauración; no suponga que la configuración/credenciales del origen pueden copiarse.' ;;
    *wp-toolkit*) printf '%s' 'WP Toolkit: en WHM > cPanel > Manage Plugins, instale/active WP Toolkit compatible, valide licencia si procede y ejecute un escaneo de sitios. Revise versiones PHP y permisos de cada WordPress.' ;;
    *comet*) printf '%s' 'Comet Backup: instale el agente/plugin desde el proveedor con su licencia, registre el destino y configure un nuevo plan de backup. Haga una restauración de prueba antes del corte.' ;;
    *cagefs*|*lve*|*governor*) printf '%s' 'CloudLinux: active una licencia válida en el destino e instale/active CageFS, LVE Manager, PHP Selector y MySQL Governor según corresponda. Ejecute la inicialización/rebuild indicada por CloudLinux y compruebe límites por cuenta.' ;;
    *clam*) printf '%s' 'ClamAV: instálelo desde WHM > Manage Plugins o la ruta recomendada para la versión de cPanel, confirme RAM/CPU suficientes y actualice firmas. Pruebe escaneo y la integración con correo.' ;;
    *csf*|*lfd*) printf '%s' 'CSF/LFD: instale una versión compatible desde el proveedor y reconstruya reglas manualmente. No copie reglas de firewall del origen: las IPs, interfaces y puertos del destino son distintos.' ;;
    *redis*|*memcached*) printf '%s' 'Redis/Memcached: instale el servicio y extensión PHP compatibles, configure escucha local/autenticación y vacíe/recree cachés. Las cachés no deben migrarse como datos de aplicación.' ;;
    *nginx*|*varnish*) printf '%s' 'Nginx/Varnish: instale la integración soportada por cPanel para el destino y replique reglas tras probarlas. Verifique puertos 80/443, SSL, proxy headers y purga de caché.' ;;
    *) printf 'Plugin/componente "%s": localice el proveedor y la licencia, confirme explícitamente compatibilidad con el SO y cPanel del destino, instale desde su repositorio oficial y pruebe la función antes del lote. No copie binarios ni directorios del origen.' "$1" ;;
  esac
}

# Compara listas delimitadas por punto y coma. Cada ausencia se añade al informe
# con una propuesta implementable; devuelve 0 siempre para no abortar el audit.
compare_components() {
  local category=$1 source_list=$2 destination_list=$3 item
  [[ -n $source_list ]] || return 0
  for item in ${source_list//;/ }; do
    [[ -z $item ]] && continue
    [[ $destination_list == *"$item"* ]] && continue
    caution "$category ausente en destino: $item. $(component_guidance "$item")"
  done
}

compatibility_audit() {
  title 'Auditoría de compatibilidad origen ↔ destino (obligatoria)'
  local src="$WORKDIR/source.snapshot" dst="$WORKDIR/destination.snapshot"
  local blockers=0 warnings=0
  COMPATIBILITY_AUDITED=1
  COMPATIBILITY_OK=0
  : > "$COMPAT_REPORT"

  # Las dos capturas son de lectura. Se guardan como evidencia de la versión que
  # se verificó justo antes de la ventana, no como una fotografía genérica.
  info 'Recogiendo versiones y servicios del DESTINO...'
  collect_snapshot local "$dst"
  info 'Recogiendo versiones y servicios del ORIGEN por SSH...'
  collect_snapshot remote "$src"

  report() { printf '%-12s %s\n' "$1" "$2" | tee -a "$COMPAT_REPORT"; }
  block() { report 'BLOQUEANTE' "$*"; blockers=$((blockers + 1)); }
  caution() { report 'AVISO' "$*"; warnings=$((warnings + 1)); }
  pass() { report 'OK' "$*"; }
  local s_os d_os s_cp d_cp s_whm d_whm s_mysql d_mysql s_arch d_arch s_selinux d_selinux s_perl d_perl s_home d_home s_root d_root s_up d_up s_php d_php s_services d_services s_apps d_apps s_third d_third s_ea d_ea s_alt d_alt
  s_os=$(snapshot_value "$src" os); d_os=$(snapshot_value "$dst" os)
  s_cp=$(snapshot_value "$src" cpanel); d_cp=$(snapshot_value "$dst" cpanel)
  s_whm=$(snapshot_value "$src" whm); d_whm=$(snapshot_value "$dst" whm)
  s_mysql=$(snapshot_value "$src" mysql); d_mysql=$(snapshot_value "$dst" mysql)
  s_arch=$(snapshot_value "$src" arch); d_arch=$(snapshot_value "$dst" arch)
  s_selinux=$(snapshot_value "$src" selinux); d_selinux=$(snapshot_value "$dst" selinux)
  s_perl=$(snapshot_value "$src" perl); d_perl=$(snapshot_value "$dst" perl)
  s_home=$(snapshot_value "$src" home_avail_mb); d_home=$(snapshot_value "$dst" home_avail_mb)
  s_root=$(snapshot_value "$src" root_avail_mb); d_root=$(snapshot_value "$dst" root_avail_mb)
  s_up=$(snapshot_value "$src" update_processes); d_up=$(snapshot_value "$dst" update_processes)
  s_php=$(snapshot_value "$src" php_versions); d_php=$(snapshot_value "$dst" php_versions)
  s_services=$(snapshot_value "$src" services)
  d_services=$(snapshot_value "$dst" services)
  s_apps=$(snapshot_value "$src" appconfig_files); d_apps=$(snapshot_value "$dst" appconfig_files)
  s_third=$(snapshot_value "$src" thirdparty_rpms); d_third=$(snapshot_value "$dst" thirdparty_rpms)
  s_ea=$(snapshot_value "$src" ea_package_names); d_ea=$(snapshot_value "$dst" ea_package_names)
  s_alt=$(snapshot_value "$src" altphp_package_names); d_alt=$(snapshot_value "$dst" altphp_package_names)

  printf 'Informe de auditoría %s\nOrigen: %s\nDestino: %s\n\n' "$(date -Is)" "$SOURCE_HOST" "$(snapshot_value "$dst" hostname)" | tee -a "$COMPAT_REPORT"
  pass "SO origen: ${s_os:-no detectado}"
  pass "SO destino: ${d_os:-no detectado}"
  # El origen puede ser antiguo; lo relevante es que el DESTINO sea un SO 64-bit
  # soportado. Se avisa explícitamente de CloudLinux 7 porque está en ELS.
  [[ $d_arch == x86_64 ]] && pass 'Arquitectura destino x86_64 compatible con cPanel.' || block "Arquitectura destino no soportada/detectada: ${d_arch:-vacía}."
  [[ $s_arch == x86_64 ]] || caution "Arquitectura origen inusual: ${s_arch:-vacía}; revisar soporte de la plataforma."
  [[ $d_os =~ (CloudLinux|AlmaLinux|Rocky|Ubuntu).*[[:space:]](8|9|10|22) ]] || caution "No se reconoce automáticamente como SO cPanel actual: $d_os"
  [[ $s_os == *'7'* ]] && caution 'El origen parece CloudLinux/RHEL 7: está en fase ELS; no actualice durante la migración.'

  # Una restauración hacia cPanel más antiguo puede perder funciones (calendario,
  # contactos, formatos). El destino debe ser igual o posterior al origen.
  local sm dm
  sm=$(version_major "$s_cp"); dm=$(version_major "$d_cp")
  [[ -n $sm && -n $dm ]] || block "No se pudo obtener versión cPanel (origen='$s_cp', destino='$d_cp')."
  if [[ -n $sm && -n $dm ]]; then
    (( dm >= sm )) && pass "cPanel destino $d_cp >= origen $s_cp." || block "cPanel destino $d_cp es anterior al origen $s_cp."
  fi
  pass "WHM origen: ${s_whm:-no detectado}; destino: ${d_whm:-no detectado}."

  # cPanel recomienda software idéntico, particularmente el motor/versión SQL.
  # Se bloquea sólo si el fabricante (MySQL vs MariaDB) o la versión mayor.menor
  # no coincide. El informe conserva la cadena completa para revisión humana.
  local s_db d_db
  s_db=$(sql_family_version "$s_mysql")
  d_db=$(sql_family_version "$d_mysql")
  [[ -n $s_db && -n $d_db ]] || block "No se pudo identificar motor SQL: origen='$s_mysql'; destino='$d_mysql'."
  [[ $s_db == "$d_db" ]] && pass "Motor SQL alineado: $s_db." || block "Motor/versión SQL distintos: origen='$s_db', destino='$d_db'. Alinee antes de migrar."

  [[ $d_selinux == Disabled || $d_selinux == disabled-or-unavailable ]] && pass "SELinux destino: $d_selinux." || block "SELinux está activo/permisivo en destino: $d_selinux. cPanel requiere desactivarlo."
  [[ -n $s_perl && -n $d_perl ]] && pass "Perl detectado: origen $s_perl; destino $d_perl." || block 'No se detectó Perl en origen o destino.'
  [[ -z $s_up ]] && pass 'No hay upcp detectado en origen.' || block "Hay actualización cPanel en origen: $s_up"
  [[ -z $d_up ]] && pass 'No hay upcp detectado en destino.' || block "Hay actualización cPanel en destino: $d_up"
  [[ ${d_home:-0} =~ ^[0-9]+$ && ${d_home:-0} -gt 10240 ]] && pass "Espacio /home destino: ${d_home} MB." || block "Espacio /home destino insuficiente/no detectado: ${d_home:-vacío} MB."
  [[ ${d_root:-0} =~ ^[0-9]+$ && ${d_root:-0} -gt 5120 ]] && pass "Espacio / destino: ${d_root} MB." || block "Espacio / destino insuficiente/no detectado: ${d_root:-vacío} MB."
  [[ ${s_home:-0} =~ ^[0-9]+$ && ${s_home:-0} -gt 1024 ]] && pass "Espacio /home origen: ${s_home} MB." || caution "Espacio /home origen bajo/no detectado: ${s_home:-vacío} MB."

  # Las versiones PHP se comparan como texto porque el inventario muestra las
  # rutas de EA4 y de ALT PHP. Si el destino no contiene alguna versión del
  # origen, se bloquea: los sitios deben poder arrancar antes de modernizarlos.
  local pair version missing_php=0
  [[ -n $s_php ]] || { caution 'No se detectaron binarios EA4/ALT PHP en origen; comprobar manualmente la ruta PHP usada por los sitios.'; missing_php=1; }
  for pair in ${s_php//;/ }; do
    version=${pair#*=}
    [[ -z $version ]] && continue
    [[ $d_php == *"=$version;"* ]] || { caution "PHP $version existe en origen y no se detecta en destino ($pair)."; missing_php=1; }
  done
  (( missing_php == 0 )) && pass "Versiones PHP detectadas en origen también disponibles en destino." || block 'Faltan versiones PHP requeridas; instale/alinee EA4 o ALT PHP y repita la auditoría.'
  caution "Revise extensiones EA4/ALT PHP por aplicación. Inventario de paquetes guardado en los snapshots; cPanel no transfiere ajustes PHP-FPM automáticamente."
  [[ $d_services == *'cpanel=active;'* && $d_services == *'httpd=active;'* && $d_services == *'exim=active;'* && $d_services == *'dovecot=active;'* ]] && pass 'Servicios destino cpanel/httpd/exim/dovecot activos.' || block "Falta servicio crítico activo en destino: $d_services"
  [[ $s_services == *'cpanel=active;'* ]] && pass 'Servicio cPanel activo en origen.' || block "Servicio cPanel no activo en origen: $s_services"
  caution 'Compruebe manualmente DNS local (named/pdns) sólo si este servidor es autoritativo; con DNS externo puede estar correctamente inactivo.'
  caution 'Compruebe desde Internet firewall, PTR, SPF, DKIM, DMARC y puertos 25/465/587/993/995; una escucha local no confirma la ruta pública.'
  caution 'Revise IPs dedicadas, MX remoto, DNSSEC, listas Mailman, Redis, mounts, cron y aplicaciones con escrituras antes de cada cuenta.'

  printf '\n== Complementos, módulos y servicios adicionales ==\n' | tee -a "$COMPAT_REPORT"
  # AppConfig incluye también módulos internos cPanel. Los que empiezan por
  # cpanel- se omiten de la comparación de terceros: cambian entre versiones y
  # los gestiona cPanel. El resto requiere una decisión explícita del operador.
  local app external_apps=''
  for app in ${s_apps//;/ }; do
    # WP Toolkit usa el prefijo cpanel- pero es un complemento operativo que sí
    # debe revisarse; los demás cpanel-* son normalmente módulos incluidos.
    [[ $app == cpanel-* && $app != cpanel-wp-toolkit* ]] || external_apps+="$app;"
  done
  compare_components 'Plugin AppConfig/WHM' "$external_apps" "$d_apps"
  compare_components 'Paquete de seguridad/backup/cache' "$s_third" "$d_third"
  compare_components 'Módulo EasyApache' "$s_ea" "$d_ea"
  compare_components 'Paquete ALT PHP' "$s_alt" "$d_alt"
  info "Inventario de plugins origen: ${s_apps:-ninguno detectado}"
  info "Inventario de paquetes adicionales origen: ${s_third:-ninguno detectado}"
  printf 'Para ver el detalle completo, abra: %s y los snapshots en %s\n' "$COMPAT_REPORT" "$WORKDIR" | tee -a "$COMPAT_REPORT"

  printf '\nResumen: %d bloqueante(s), %d aviso(s). Informe: %s\n' "$blockers" "$warnings" "$COMPAT_REPORT" | tee -a "$COMPAT_REPORT"
  if (( blockers == 0 )); then
    COMPATIBILITY_OK=1
    # Los avisos de plugins no son bloqueantes de forma automática: algunos son
    # opcionales o los sustituye una función moderna de cPanel. Exigimos que una
    # persona los revise, y registramos esa confirmación para que no queden cabos.
    if (( warnings > 0 )); then
      printf '\nLea cada AVISO del informe. Para declarar revisados los complementos y servicios, escriba REVISION_COMPLETA.\n'
      local review
      review=$(ask 'Confirmación de revisión')
      [[ $review == REVISION_COMPLETA ]] && COMPONENTS_REVIEWED=1 || COMPONENTS_REVIEWED=0
      (( COMPONENTS_REVIEWED == 1 )) || warn 'Complementos pendientes: Live Transfer seguirá bloqueado hasta repetir auditoría y confirmar revisión.'
    else
      COMPONENTS_REVIEWED=1
    fi
    info 'Auditoría técnica superada. Revise y cierre los avisos antes de la ventana.'
  else
    COMPATIBILITY_OK=0
    error 'Auditoría NO superada: Live Transfer permanece bloqueado.'
  fi
}

# -----------------------------------------------------------------------------
# Comprobaciones previas (no modifican configuración)
# -----------------------------------------------------------------------------
preflight() {
  title 'Preflight: controles previos sin cambios'
  local failed=0

  # Esta pequeña función permite continuar y mostrar TODOS los fallos, en vez de
  # parar en el primero. Cada comando se ejecuta tal como se muestra en el log.
  check() {
    local description=$1; shift
    if "$@"; then info "OK: $description"; else error "FALLO: $description"; failed=1; fi
  }

  check 'El asistente se ejecuta como root' test "$(id -u)" -eq 0
  check 'Existe el cliente cPanel de transferencia' test -x /usr/local/cpanel/scripts/transfer_accounts_as_root
  check 'Existe la comprobación de hostname cPanel' test -x /usr/local/cpanel/scripts/ensure_hostname_resolves
  check 'El hostname del destino resuelve correctamente' /usr/local/cpanel/scripts/ensure_hostname_resolves
  check 'La clave SSH privada se puede leer' test -r "$SSH_IDENTITY"
  check 'SSH al origen funciona sin contraseña' ssh "${SSH_OPTS[@]}" "root@${SOURCE_HOST}" 'test -x /usr/local/cpanel/scripts/pkgacct'
  # cPanel advierte que skip-name-resolve puede causar fallos serios al restaurar.
  check 'MySQL no declara skip-name-resolve' bash -c "! grep -Eq '^[[:space:]]*skip-name-resolve' /etc/my.cnf 2>/dev/null"
  # Sólo es un mínimo. El tamaño real se conoce después de inventariar cuentas.
  check 'Hay al menos 10 GB libres en /home' bash -c "df -Pm /home | awk 'NR==2 {exit !(\$4 > 10240)}'"

  printf '\nOrigen declarado: %s (%s) | Destino declarado: %s\n' "$SOURCE_HOST" "$SOURCE_IP" "$DEST_IP"
  cat <<'TEXT'

Controles manuales que siguen siendo obligatorios:
  * DNS autoritativo y TTL 300 para A/AAAA/MX/mail/webmail/autodiscover.
  * SPF que autorice IP antigua y nueva; PTR/rDNS y HELO del destino; DKIM/DMARC.
  * Versiones compatibles de MariaDB/MySQL, PHP, EasyApache y CloudLinux.
  * Firewall: SSH entre servidores y puertos web/correo públicos en ambos.
  * Backup restaurable y espacio > 2 x cuenta más grande + 1 GB.
TEXT
  (( failed == 0 )) || warn 'Corrija los fallos antes de encolar cualquier transferencia.'
}

# -----------------------------------------------------------------------------
# Inventario y selección de cuentas (sólo lectura en el origen)
# -----------------------------------------------------------------------------
inventory() {
  title 'Inventario de cuentas en el origen (sólo lectura)'
  info "Consultando /var/cpanel/users y /home en $SOURCE_HOST..."

  # El here-document se ejecuta en el origen. Va entre comillas simples para que
  # las variables $f, $u, etc. se expandan allí, no en el destino.
  ssh "${SSH_OPTS[@]}" "root@${SOURCE_HOST}" 'bash -s' > "$INVENTORY_FILE" <<'REMOTE'
set -Eeuo pipefail
printf 'user\towner\tprimary_domain\tdisk_used_mb\tplan\tsuspended\n'
for f in /var/cpanel/users/*; do
  [ -f "$f" ] || continue
  u=${f##*/}
  domain=$(awk -F= '$1=="DNS"{print $2; exit}' "$f")
  owner=$(awk -F= '$1=="OWNER"{print $2; exit}' "$f")
  plan=$(awk -F= '$1=="PLAN"{print $2; exit}' "$f")
  suspended=$(awk -F= '$1=="SUSPENDED"{print $2; exit}' "$f")
  used=$(du -sm "/home/$u" 2>/dev/null | awk '{print $1}')
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$u" "$owner" "$domain" "${used:-0}" "$plan" "$suspended"
done
REMOTE

  # column mejora la lectura humana si está instalado. El TSV original conserva
  # todos los valores y puede abrirse directamente en una hoja de cálculo.
  if command -v column >/dev/null 2>&1; then column -t -s $'\t' "$INVENTORY_FILE"; else cat "$INVENTORY_FILE"; fi
  awk -F '\t' 'NR > 1 {print $1}' "$INVENTORY_FILE" > "$ACCOUNTS_FILE"
  info "Inventario guardado: $INVENTORY_FILE"
  info "Lista inicial guardada: $ACCOUNTS_FILE"
  warn 'Revise resellers, cuentas suspendidas, DNS/MX externos e IPs dedicadas antes de elegir cuentas.'
}

select_accounts() {
  title 'Selección de cuentas para el siguiente lote'
  [[ -s $INVENTORY_FILE ]] || { warn 'Primero ejecute la opción de inventario.'; return; }
  cat <<'TEXT'
No seleccione todo por comodidad: empiece con UNA cuenta piloto poco crítica.
No seleccione aún cuentas con IP dedicada, MX/DNS externos, comercio con muchos
pedidos, bases de datos con mucha escritura, Redis, montajes externos o un plugin
pendiente. Esas cuentas requieren un plan individual que debe anotarse antes.

Qué significa cada opción:
  1) Copia todos los usuarios al fichero de lote. Úsela sólo tras validar piloto.
  2) Permite escribir una lista pequeña de usuarios ya vistos en el inventario.
  3) Abre el fichero: un usuario por línea; use # para anotaciones/comentarios.
TEXT
  printf 'Opciones:\n  1) Todas las cuentas inventariadas\n  2) Escribir usuarios separados por espacios\n  3) Editar la lista con el editor (vi por defecto)\n'
  local option users editor
  option=$(ask 'Elija una opción' '1')
  case $option in
    1)
      awk -F '\t' 'NR > 1 {print $1}' "$INVENTORY_FILE" > "$ACCOUNTS_FILE"
      ;;
    2)
      printf 'Escriba sólo nombres de usuario cPanel, no dominios ni correos. Ejemplo: cliente1 tienda2\n'
      users=$(ask 'Usuarios cPanel (ej.: cliente1 cliente2)')
      : > "$ACCOUNTS_FILE"
      for user in $users; do
        if valid_user "$user" && awk -F '\t' -v u="$user" 'NR>1 && $1==u {found=1} END {exit !found}' "$INVENTORY_FILE"; then
          printf '%s\n' "$user" >> "$ACCOUNTS_FILE"
        else
          warn "Se omite '$user': no tiene formato válido o no existe en el inventario."
        fi
      done
      ;;
    3)
      editor=${EDITOR:-vi}
      info "Se abrirá $ACCOUNTS_FILE con $editor. Deje un usuario por línea; # inicia comentario."
      "$editor" "$ACCOUNTS_FILE"
      ;;
    *) warn 'Opción no válida.'; return ;;
  esac
  # Elimina líneas vacías/comentarios y duplicados sin alterar el fichero editado
  # hasta haber terminado correctamente. Esto es seguro: sólo modifica la lista.
  awk '!/^[[:space:]]*($|#)/ {sub(/[[:space:]]*#.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, ""); if (!seen[$0]++) print}' "$ACCOUNTS_FILE" > "$ACCOUNTS_FILE.tmp"
  mv "$ACCOUNTS_FILE.tmp" "$ACCOUNTS_FILE"
  printf '\nCuentas seleccionadas:\n'; nl -ba "$ACCOUNTS_FILE"
  info "Revise esta lista. Live Transfer se lanzará sólo para estas cuentas."
}

# -----------------------------------------------------------------------------
# Protección y verificación DNS: zona completa, SPF, DKIM y DMARC
# -----------------------------------------------------------------------------
# La Transfer Tool actualiza la zona cuando se habilita update_dns_zone. Aun así,
# se exporta una copia ANTES de cada cuenta: sirve como evidencia y como fuente
# exacta para reconstruir registros si el DNS autoritativo está fuera de cPanel.

valid_domain() { [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && $1 == *.* ]]; }

user_domains_on_source() {
  local user=$1
  # /etc/userdomains relaciona todos los dominios (principal, addon, alias y
  # subdominios) con el usuario cPanel. Se eliminan duplicados y espacios.
  ssh "${SSH_OPTS[@]}" "root@${SOURCE_HOST}" "awk -F: -v u='$user' '{gsub(/[[:space:]]/, \"\", \$2); if (\$2==u) print \$1}' /etc/userdomains 2>/dev/null | sort -u"
}

export_dns_before_transfer() {
  local user=$1 dns_dir="$WORKDIR/dns-source/$user" domain
  mkdir -p "$dns_dir"
  info "Guardando copia DNS del origen para $user antes de cualquier cambio..."
  user_domains_on_source "$user" > "$dns_dir/domains.txt"
  [[ -s $dns_dir/domains.txt ]] || { warn "No se detectaron dominios de $user en /etc/userdomains. No se encola hasta revisarlo."; return 1; }
  while IFS= read -r domain; do
    valid_domain "$domain" || { warn "Dominio inválido ignorado en export DNS: $domain"; continue; }
    # export_zone_files entrega el fichero de zona en formato RFC-1035 envuelto
    # por la API. dumpzone ofrece una segunda vista útil para inspección humana.
    ssh "${SSH_OPTS[@]}" "root@${SOURCE_HOST}" "whmapi1 --output=jsonpretty export_zone_files zone='$domain'" > "$dns_dir/$domain.zone.json" 2> "$dns_dir/$domain.export.err" || true
    ssh "${SSH_OPTS[@]}" "root@${SOURCE_HOST}" "whmapi1 --output=jsonpretty dumpzone domain='$domain'" > "$dns_dir/$domain.dump.json" 2> "$dns_dir/$domain.dump.err" || true
    # Extracto específico para que un operador pueda copiar los TXT críticos al
    # panel DNS externo sin tener que buscar dentro del volcado completo.
    grep -Eia 'v=spf1|v=DMARC1|DKIM1|_domainkey|[[:space:]]MX[[:space:]]|[[:space:]]CAA[[:space:]]|[[:space:]]SRV[[:space:]]' \
      "$dns_dir/$domain."*.json > "$dns_dir/$domain.critical-records.txt" 2>/dev/null || true
  done < "$dns_dir/domains.txt"
  info "Copia DNS del origen: $dns_dir"
  info 'Incluye zona completa y extracto SPF/DKIM/DMARC/MX/CAA/SRV por dominio.'
}

verify_dns_after_transfer() {
  local user=$1 dns_src="$WORKDIR/dns-source/$user" dns_dst="$WORKDIR/dns-destination/$user"
  local domain source_dump destination_dump public_txt
  mkdir -p "$dns_dst"
  [[ -s $dns_src/domains.txt ]] || { warn 'No existe export DNS previa; no se puede comparar. Ejecute el backup DNS antes de transferir la cuenta.'; return; }
  title "Verificación DNS, SPF, DKIM y DMARC: $user"
  cat <<'TEXT'
Esta verificación confirma que el destino contiene una zona y que conserva al
menos la PRESENCIA de los registros críticos. DKIM puede tener una clave distinta
pero válida después de migrar; por eso se valida su existencia, no su texto exacto.
Si los NS públicos son externos, el asistente no puede publicar cambios: use los
ficheros de evidencia generados para aplicarlos en el proveedor DNS y vuelva a
consultar desde Internet.
TEXT
  while IFS= read -r domain; do
    valid_domain "$domain" || continue
    source_dump="$dns_src/$domain.dump.json"
    destination_dump="$dns_dst/$domain.dump.json"
    whmapi1 --output=jsonpretty dumpzone domain="$domain" > "$destination_dump" 2> "$dns_dst/$domain.dump.err" || true
    printf '\nDominio: %s\n' "$domain" | tee -a "$dns_dst/verification.txt"
    if [[ ! -s $destination_dump ]] || ! grep -q '"result"[[:space:]]*:[[:space:]]*1' "$destination_dump"; then
      error "No hay zona DNS local válida en destino para $domain. No cierre la migración."
      continue
    fi
    for record in SPF DKIM DMARC; do
      case $record in
        SPF) pattern='v=spf1' ;;
        DKIM) pattern='DKIM1|_domainkey' ;;
        DMARC) pattern='v=DMARC1' ;;
      esac
      if grep -Eia -q "$pattern" "$source_dump" 2>/dev/null; then
        if grep -Eia -q "$pattern" "$destination_dump"; then
          info "$domain: $record presente en destino."
        else
          error "$domain: $record existía en origen y falta en destino. Revise $dns_src/$domain.critical-records.txt"
        fi
      else
        warn "$domain: no se detectó $record en origen; confirme si el proveedor DNS lo gestiona externamente."
      fi
    done
    if command -v dig >/dev/null 2>&1; then
      public_txt=$(dig +short TXT "$domain" 2>/dev/null || true)
      printf '%s\n' "$public_txt" > "$dns_dst/$domain.public-txt.txt"
      printf 'TXT públicos: %s\n' "${public_txt:-sin respuesta}" | tee -a "$dns_dst/verification.txt"
      dig +short MX "$domain" > "$dns_dst/$domain.public-mx.txt" 2>/dev/null || true
      dig +short NS "$domain" > "$dns_dst/$domain.public-ns.txt" 2>/dev/null || true
    else
      warn 'No existe dig en destino: consulte TXT/MX/NS públicos desde una red externa.'
    fi
  done < "$dns_src/domains.txt"
  cat <<TEXT

Evidencia de origen: $dns_src
Verificación de destino: $dns_dst
Si DNS es externo, aplique los registros del extracto *.critical-records.txt y
la zona exportada al proveedor DNS. Preserve TXT, MX, CAA, SRV y DNSSEC; no
sobrescriba la zona completa sin comparar registros propios del proveedor.
TEXT
}

# -----------------------------------------------------------------------------
# Estado operativo por cuenta: cron y usuarios/permisos de bases de datos
# -----------------------------------------------------------------------------
# Live Transfer lleva la configuración de la cuenta, pero estas copias permiten
# comprobarlo de forma independiente y reparar sólo tras confirmación explícita.
# Nunca se guardan contraseñas: SHOW GRANTS muestra privilegios, no credenciales.

export_account_operational_state() {
  local user=$1 state_dir="$WORKDIR/account-state-source/$user" remote_dir
  mkdir -p "$state_dir"
  remote_dir="/root/.cpanel-migration-state-${user}-$(date +%s)"
  info "Guardando cron y permisos de bases de datos del origen para $user..."
  # El origen crea una carpeta temporal privada, la empaqueta por stdout y la
  # borra antes de cerrar. Así no quedan ficheros de auditoría permanentes allí.
  ssh "${SSH_OPTS[@]}" "root@${SOURCE_HOST}" "bash -s -- '$user' '$remote_dir'" <<'REMOTE' | tar -xzf - -C "$state_dir"
set -Eeuo pipefail
user=$1
dir=$2
mkdir -p "$dir"
# El crontab se guarda incluso si no hay tareas; el fichero .status diferencia
# una cuenta sin cron de un error de lectura.
if crontab -u "$user" -l > "$dir/crontab.txt" 2> "$dir/crontab.err"; then echo present > "$dir/crontab.status"; else echo absent-or-error > "$dir/crontab.status"; fi
# Sólo se consultan usuarios de BD con prefijo de cuenta o el nombre principal.
# El resultado incluye Host porque user@localhost y user@'%' son privilegios
# distintos. La consulta usa el socket local autenticado como root.
mysql --batch --skip-column-names -e "SELECT User,Host FROM mysql.user WHERE User='${user}' OR User LIKE '${user}\\_%'" > "$dir/mysql-users.tsv" 2> "$dir/mysql-users.err" || true
: > "$dir/mysql-grants.sql"
while IFS=$'\t' read -r dbuser host; do
  [ -n "$dbuser" ] || continue
  printf -- '-- %s@%s\n' "$dbuser" "$host" >> "$dir/mysql-grants.sql"
  # Se escapan comillas simples por seguridad aunque los nombres cPanel normales
  # no las contienen. SHOW GRANTS entrega sentencias que sirven para comparar.
  escuser=${dbuser//\'/\'\'}; eschost=${host//\'/\'\'}
  mysql --batch --skip-column-names -e "SHOW GRANTS FOR '${escuser}'@'${eschost}'" >> "$dir/mysql-grants.sql" 2>> "$dir/mysql-grants.err" || true
done < "$dir/mysql-users.tsv"
# La relación que conoce cPanel entre cuenta, bases y usuarios es útil si se debe
# reparar después con dbmaptool/restoregrants; se copia como evidencia, no secreto.
cp -a "/var/cpanel/databases/${user}.json" "$dir/cpanel-databases.json" 2>/dev/null || true
tar -C "$dir" -czf - .
rm -rf "$dir"
REMOTE
  info "Estado operativo de cuenta guardado: $state_dir"
}

validate_account_operational_state() {
  local user=$1 src="$WORKDIR/account-state-source/$user" dst="$WORKDIR/account-state-destination/$user"
  local dbuser host answer
  mkdir -p "$dst"
  [[ -d $src ]] || { warn 'No existe copia previa de cron/grants; no se puede comparar esta cuenta.'; return; }
  title "Validación de cron y permisos de BBDD: $user"

  if crontab -u "$user" -l > "$dst/crontab.txt" 2> "$dst/crontab.err"; then echo present > "$dst/crontab.status"; else echo absent-or-error > "$dst/crontab.status"; fi
  if diff -u "$src/crontab.txt" "$dst/crontab.txt" > "$dst/crontab.diff" 2>/dev/null; then
    info 'Cron de la cuenta coincide con la copia del origen.'
  else
    error "Cron distinto o ausente. Revise $dst/crontab.diff antes de seguir."
    printf 'Si la diferencia es incorrecta, puede RESTABLECER el crontab origen; esto reemplaza el crontab actual de %s.\n' "$user"
    answer=$(ask 'Escriba RESTABLECER_CRON para aplicar la copia o pulse Enter para no cambiar nada')
    if [[ $answer == RESTABLECER_CRON ]]; then
      crontab -u "$user" "$src/crontab.txt"
      info 'Cron restaurado desde la copia previa. Pruebe manualmente cada comando y ruta.'
    fi
  fi

  : > "$dst/mysql-grants.sql"
  if [[ -s $src/mysql-users.tsv ]]; then
    while IFS=$'\t' read -r dbuser host; do
      [[ -n $dbuser ]] || continue
      printf -- '-- %s@%s\n' "$dbuser" "$host" >> "$dst/mysql-grants.sql"
      mysql --batch --skip-column-names -e "SHOW GRANTS FOR '${dbuser//\'/\'\'}'@'${host//\'/\'\'}'" >> "$dst/mysql-grants.sql" 2>> "$dst/mysql-grants.err" || true
    done < "$src/mysql-users.tsv"
    if diff -u "$src/mysql-grants.sql" "$dst/mysql-grants.sql" > "$dst/mysql-grants.diff" 2>/dev/null; then
      info 'Usuarios y grants MySQL/MariaDB de la cuenta coinciden con el origen.'
    else
      error "Grants distintos o usuarios ausentes. Revise $dst/mysql-grants.diff y pruebe la aplicación."
      printf 'Si las BBDD pertenecen a la cuenta y no hay colisiones, cPanel puede reconstruir grants desde su mapa interno.\n'
      answer=$(ask 'Escriba RESTAURAR_GRANTS para ejecutar restoregrants --all, o pulse Enter para no cambiar nada')
      if [[ $answer == RESTAURAR_GRANTS ]]; then
        /usr/local/cpanel/bin/restoregrants --cpuser="$user" --db=mysql --all
        info 'restoregrants ejecutado. Repita esta validación y pruebe la aplicación.'
      fi
    fi
  else
    info 'El origen no informó usuarios MySQL con prefijo de esta cuenta.'
  fi
  cat <<TEXT
Archivos de comparación: $dst
Los grants de BBDD remotas, PostgreSQL, usuarios compartidos o nombres no
estándar requieren revisión manual. No se copian contraseñas de BBDD.
TEXT
}

# -----------------------------------------------------------------------------
# Inventario global: firewall, cron de sistema, usuarios y servicios
# -----------------------------------------------------------------------------
# No se aplican estas configuraciones automáticamente. Las reglas de firewall y
# cron global contienen IPs, rutas y acciones específicas del origen; clonarlas
# puede bloquear SSH, duplicar backups o enviar correo dos veces.

server_operational_inventory() {
  title 'Inventario global y plan de migración de servidor'
  local base="$WORKDIR/server-state" src="$base/source" dst="$base/destination" plan="$base/SERVER-LEVEL-MIGRATION-PLAN.md"
  mkdir -p "$src" "$dst"
  info 'Recogiendo firewall, cron, usuarios y servicios del ORIGEN (sólo lectura)...'
  ssh "${SSH_OPTS[@]}" "root@${SOURCE_HOST}" 'bash -s' <<'REMOTE' | tar -xzf - -C "$src"
set -Eeuo pipefail
d=$(mktemp -d /root/.cpanel-server-state.XXXXXX)
iptables-save > "$d/iptables-save.txt" 2> "$d/iptables-save.err" || true
nft list ruleset > "$d/nft-ruleset.txt" 2> "$d/nft-ruleset.err" || true
firewall-cmd --list-all-zones > "$d/firewalld-zones.txt" 2> "$d/firewalld-zones.err" || true
csf -l > "$d/csf-rules.txt" 2> "$d/csf-rules.err" || true
csf -g 0.0.0.0 > "$d/csf-config-hint.txt" 2> "$d/csf-config-hint.err" || true
crontab -l > "$d/root-crontab.txt" 2> "$d/root-crontab.err" || true
find /etc/cron.d /etc/cron.daily /etc/cron.hourly /etc/cron.weekly /etc/cron.monthly -maxdepth 1 -type f -printf '%p\n' 2>/dev/null | sort > "$d/system-cron-files.txt"
getent passwd | awk -F: '$3>=1000 {print $1":"$3":"$4":"$6":"$7}' | sort > "$d/users-uid-ge-1000.txt"
# Separa identidades de sistema AJENAS a cPanel: las cuentas cPanel se migran
# con Transfer Tool y no deben crearse una segunda vez. El formato usa | para
# conservar usuario, UID, grupo primario, GID, home, shell y comentario.
: > "$d/custom-os-users.tsv"
while IFS=: read -r name _ uid gid gecos home shell; do
  [ "$uid" -ge 1000 ] 2>/dev/null || continue
  [ -f "/var/cpanel/users/$name" ] && continue
  group=$(getent group "$gid" | awk -F: '{print $1; exit}')
  printf '%s|%s|%s|%s|%s|%s|%s\n' "$name" "$uid" "$group" "$gid" "$home" "$shell" "$gecos" >> "$d/custom-os-users.tsv"
  id -nG "$name" 2>/dev/null | tr ' ' ',' > "$d/groups-$name.txt" || true
  [ -d "$home" ] && stat -c '%n|%U|%G|%a|%A' "$home" > "$d/home-$name.permissions.txt" || true
  # Sudoers se inventaría para revisión, nunca se replica de forma automática.
  grep -R -E "(^|[^[:alnum:]_-])${name}([^[:alnum:]_-]|$)" /etc/sudoers /etc/sudoers.d 2>/dev/null > "$d/sudo-$name.txt" || true
done < <(getent passwd)
getent group | awk -F: '$3>=1000 {print $1"|"$3"|"$4}' | sort > "$d/groups-gid-ge-1000.tsv"
systemctl list-unit-files --type=service --state=enabled --no-legend 2>/dev/null | awk '{print $1}' | sort > "$d/enabled-services.txt"
ss -lntup > "$d/listening-ports.txt" 2> "$d/listening-ports.err" || true
tar -C "$d" -czf - .
rm -rf "$d"
REMOTE
  info 'Recogiendo estado equivalente del DESTINO (sólo lectura)...'
  iptables-save > "$dst/iptables-save.txt" 2> "$dst/iptables-save.err" || true
  nft list ruleset > "$dst/nft-ruleset.txt" 2> "$dst/nft-ruleset.err" || true
  firewall-cmd --list-all-zones > "$dst/firewalld-zones.txt" 2> "$dst/firewalld-zones.err" || true
  csf -l > "$dst/csf-rules.txt" 2> "$dst/csf-rules.err" || true
  crontab -l > "$dst/root-crontab.txt" 2> "$dst/root-crontab.err" || true
  find /etc/cron.d /etc/cron.daily /etc/cron.hourly /etc/cron.weekly /etc/cron.monthly -maxdepth 1 -type f -printf '%p\n' 2>/dev/null | sort > "$dst/system-cron-files.txt"
  getent passwd | awk -F: '$3>=1000 {print $1":"$3":"$4":"$6":"$7}' | sort > "$dst/users-uid-ge-1000.txt"
  : > "$dst/custom-os-users.tsv"
  while IFS=: read -r name _ uid gid gecos home shell; do
    [ "$uid" -ge 1000 ] 2>/dev/null || continue
    [ -f "/var/cpanel/users/$name" ] && continue
    group=$(getent group "$gid" | awk -F: '{print $1; exit}')
    printf '%s|%s|%s|%s|%s|%s|%s\n' "$name" "$uid" "$group" "$gid" "$home" "$shell" "$gecos" >> "$dst/custom-os-users.tsv"
  done < <(getent passwd)
  getent group | awk -F: '$3>=1000 {print $1"|"$3"|"$4}' | sort > "$dst/groups-gid-ge-1000.tsv"
  systemctl list-unit-files --type=service --state=enabled --no-legend 2>/dev/null | awk '{print $1}' | sort > "$dst/enabled-services.txt"
  ss -lntup > "$dst/listening-ports.txt" 2> "$dst/listening-ports.err" || true
  cat > "$plan" <<TEXT
# Plan de migración global — revisión obligatoria

Evidencias del origen: $src
Evidencias del destino: $dst

## Firewall

Compare iptables, nftables, firewalld y CSF. Replique únicamente reglas de
negocio y allowlists necesarias, adaptando IPs, interfaces y redes del destino.
Antes de aplicar cualquier regla, mantenga consola del proveedor abierta y
permita SSH del operador, 2087, 80/443, 25/465/587, 110/143/993/995 y DNS si el
destino es autoritativo. Pruebe las reglas en una ventana corta; nunca copie el
fichero firewall completo sobre una máquina con red distinta.

## Cron y usuarios de sistema

Los cron de cada cuenta cPanel se validan por cuenta. Revise root-crontab y los
ficheros /etc/cron.*: migre sólo tareas propias que no dupliquen backup, upcp,
facturación, monitorización o colas. Cree usuarios no-cPanel uno a uno, con UID,
grupos, home, shell, claves y sudo mínimos; no copie /etc/passwd ni /etc/shadow.

## Configuración cPanel/WHM de servidor

En WHM > Transfers > Transfer Tool, use la pestaña Service Configurations y
revise previamente AutoSSL, Backups, whmconf, Database Server, EasyApache, Exim,
GreyList, Hulk, ModSecurity y temas. Transfiera sólo configuraciones compatibles
y valide cada una en destino. Los perfiles PHP-FPM por dominio requieren revisión
manual tras la transferencia.

## Cierre

Compare enabled-services y listening-ports, instale plugins/licencias pendientes,
pruebe backups/restauración, alertas, correo y acceso de administración antes de
considerar el destino operativo.
TEXT
  info "Plan global generado: $plan"
  info 'No se ha aplicado ni copiado ninguna regla de firewall, cron global ni usuario de sistema.'
}

# -----------------------------------------------------------------------------
# Migración interactiva de usuarios y grupos del SO no gestionados por cPanel
# -----------------------------------------------------------------------------
# El objetivo es reproducir identidad Unix y permisos de ficheros sin trasladar
# secretos: las cuentas se crean bloqueadas y el operador restablece credenciales
# por un canal seguro. Las reglas sudoers nunca se copian automáticamente.

valid_os_name() { [[ $1 =~ ^[a-z_][a-z0-9_-]*[$]?$ ]]; }
# Evita que un registro inesperado de passwd use /, /root o rutas con .. como
# home de una identidad migrada. Para rutas de servicio no estándar, el operador
# debe revisar el plan y crearlas manualmente.
valid_home_path() { [[ $1 == /home/* || $1 == /srv/* || $1 == /opt/* || $1 == /var/lib/* ]] && [[ $1 != *..* && $1 != *' '* ]]; }

migrate_os_identities() {
  title 'Migrar usuarios y grupos del SO — confirmación por identidad'
  local src="$WORKDIR/server-state/source" users="$src/custom-os-users.tsv"
  local name uid pgroup gid home shell gecos groups answer group current_gid
  [[ -s $users ]] || { warn 'Ejecute primero la opción 3 (Inventario global).'; return; }
  cat <<'TEXT'
Esta opción trata únicamente usuarios del SO con UID >=1000 que NO son cuentas
cPanel. Las cuentas cPanel se crean mediante Live Transfer y no se deben crear
aquí. Por seguridad:
  * cada usuario se crea con contraseña BLOQUEADA;
  * los hashes de /etc/shadow no se copian;
  * sudoers se deja para revisión y aplicación manual con visudo;
  * la copia del home es opcional y NO borra archivos existentes en destino.
TEXT
  printf '\nUsuarios detectados en el origen:\n'
  awk -F'|' '{printf "  %-20s UID=%-6s GID=%-6s grupo=%-16s home=%s shell=%s\n", $1,$2,$4,$3,$5,$6}' "$users"
  while IFS='|' read -r name uid pgroup gid home shell gecos; do
    valid_os_name "$name" && valid_os_name "$pgroup" || { warn "Identidad con formato no seguro, se omite: $name / $pgroup"; continue; }
    valid_home_path "$home" || { warn "Home fuera de rutas permitidas o inseguro, se omite: $name -> $home"; continue; }
    printf '\nUsuario %s (UID %s, grupo primario %s/%s, home %s).\n' "$name" "$uid" "$pgroup" "$gid" "$home"
    answer=$(ask 'Escriba MIGRAR_USUARIO para crear/verificarlo, S para saltar o Enter para no cambiar nada')
    [[ $answer == MIGRAR_USUARIO ]] || { info "Usuario omitido: $name"; continue; }

    # Crear primero el grupo primario manteniendo su GID. Si existe un grupo con
    # igual nombre pero GID distinto, o igual GID con otro nombre, se detiene esa
    # identidad para evitar asignar archivos a un principal incorrecto.
    if getent group "$pgroup" >/dev/null; then
      current_gid=$(getent group "$pgroup" | awk -F: '{print $3}')
      [[ $current_gid == "$gid" ]] || { error "Conflicto: grupo $pgroup usa GID $current_gid, no $gid."; continue; }
    elif getent group "$gid" >/dev/null; then
      error "Conflicto: GID $gid ya pertenece a $(getent group "$gid" | awk -F: '{print $1}')."; continue
    else
      groupadd -g "$gid" "$pgroup"
      info "Grupo creado: $pgroup (GID $gid)."
    fi

    if id "$name" >/dev/null 2>&1; then
      [[ $(id -u "$name") == "$uid" && $(id -g "$name") == "$gid" ]] || { error "Conflicto: usuario $name ya existe con UID/GID distintos."; continue; }
      info "Usuario $name ya existe con UID/GID coincidentes; se revisan grupos y home."
    else
      # -m crea home sólo si falta; -p no se usa. La cuenta queda bloqueada para
      # impedir accesos hasta que el administrador establezca una credencial.
      useradd -u "$uid" -g "$pgroup" -d "$home" -s "$shell" -c "$gecos" -m "$name"
      passwd -l "$name" >/dev/null
      info "Usuario creado y bloqueado: $name. Restablezca contraseña/MFA por canal seguro si procede."
    fi

    groups=$(cat "$src/groups-$name.txt" 2>/dev/null || true)
    if [[ -n $groups ]]; then
      local usable_groups='' g
      IFS=',' read -r -a group_list <<< "$groups"
      for g in "${group_list[@]}"; do
        getent group "$g" >/dev/null && usable_groups+="${usable_groups:+,}$g" || warn "Grupo suplementario no existe en destino y no se añade: $g"
      done
      [[ -n $usable_groups ]] && usermod -G "$usable_groups" "$name"
    fi

    if [[ -d $home ]]; then
      answer=$(ask "Escriba COPIAR_HOME para sincronizar $home preservando dueño, modo, ACL y xattrs; Enter para omitir")
      if [[ $answer == COPIAR_HOME ]]; then
        # --numeric-ids conserva UID/GID ya validados. -A/-X llevan ACL y
        # atributos extendidos; sin --delete nunca elimina contenido existente.
        rsync -aHAX --numeric-ids --protect-args -e "ssh -i $SSH_IDENTITY -p $SSH_PORT -o BatchMode=yes" \
          "root@${SOURCE_HOST}:${home%/}/" "${home%/}/"
        chown "$uid:$gid" "$home"
        info "Home sincronizado sin borrado: $home"
      fi
    else
      warn "Home no existe/no es directorio en origen: $home"
    fi
    if [[ -s $src/sudo-$name.txt ]]; then
      warn "Hay reglas sudoers para $name en $src/sudo-$name.txt. Revise y aplique manualmente con visudo; no se copian automáticamente."
    fi
  done < "$users"
}

# -----------------------------------------------------------------------------
# Cambio real: encolado de Live Transfer
# -----------------------------------------------------------------------------
queue_transfers() {
  title 'Encolar Live Transfer — CAMBIO EN PRODUCCIÓN'
  # No basta con haber ejecutado preflight: esta comprobación compara ambas
  # plataformas y evita que un operador salte directamente a un cambio real.
  (( COMPATIBILITY_AUDITED == 1 && COMPATIBILITY_OK == 1 && COMPONENTS_REVIEWED == 1 )) || {
    error 'Live Transfer bloqueado: ejecute/supere la auditoría y confirme la revisión de complementos (opción 2).'
    return
  }
  [[ -s $ACCOUNTS_FILE ]] || { warn 'Primero inventaríe y seleccione al menos una cuenta.'; return; }
  printf 'Se encolarán estas cuentas desde %s hacia ESTE destino:\n' "$SOURCE_HOST"
  nl -ba "$ACCOUNTS_FILE"
  cat <<'TEXT'

Al completar cada Live Transfer, cPanel puede cambiar DNS/MX de la cuenta,
re-copiar buzones y suspender/proxy la cuenta del origen. Confirme que está en
la ventana aprobada, que se han realizado las validaciones previas y que existe
un plan de reversión por cuenta.
TEXT
  confirm '¿Desea continuar a la confirmación final?' || { info 'No se ha encolado ninguna cuenta.'; return; }
  local phrase
  phrase=$(ask 'Escriba MIGRAR para autorizar el cambio')
  [[ $phrase == MIGRAR ]] || { warn 'Frase incorrecta. Operación cancelada sin cambios.'; return; }

  # tee deja constancia de la salida de cPanel sin ocultarla al operador.
  printf '\n=== Inicio de encolado: %s ===\n' "$(date -Is)" | tee -a "$LOG_FILE"
  local user action
  while IFS= read -r user || [[ -n $user ]]; do
    [[ -z $user ]] && continue
    valid_user "$user" || { warn "Se omite usuario inválido en la lista: $user"; continue; }
    # Restaurar sobre un usuario existente puede sobrescribir ficheros o provocar
    # renombrados de base de datos. La guía oficial recomienda un destino limpio;
    # se bloquea por cuenta, incluso si el resto del lote es válido.
    [[ ! -e "/var/cpanel/users/$user" ]] || { error "No se encola $user: ya existe en el destino. Revise cuenta/BD antes de continuar."; continue; }
    # Confirmación por cuenta: permite detener un lote antes de una cuenta con
    # particularidades (BD muy activa, MX externo, IP dedicada, etc.).
    printf '\nDecisión para %s:\n  E = encolar su Live Transfer ahora (cambio real).\n  S = saltarla y continuar con la siguiente.\n  T = terminar este lote sin tocar las restantes.\n' "$user"
    action=$(ask "Cuenta $user: [E]ncolar, [S]altar o [T]erminar lote" 'E')
    case ${action,,} in
      e|'') ;;
      s) info "Saltada: $user"; continue ;;
      t) warn 'Lote detenido por el operador.'; break ;;
      *) warn "Respuesta no válida; se salta $user por seguridad."; continue ;;
    esac
    # Si no se puede guardar la zona fuente, abortamos esta cuenta. Sin esa copia
    # no habría forma segura de demostrar o reconstruir DKIM/SPF/DMARC después.
    export_dns_before_transfer "$user" || { error "No se encola $user hasta resolver la exportación DNS."; continue; }
    # Conserva cron y grants antes de que cPanel toque la cuenta. Si la exportación
    # falla se detiene la cuenta: la validación posterior necesita esta referencia.
    export_account_operational_state "$user" || { error "No se encola $user hasta resolver la copia de cron/grants."; continue; }
    info "Encolando $user. Este comando NO confirma la finalización; consulte WHM."
    # --enqueue=live_transfer=1 activa Live Transfer. update_dns_zone=1 expresa
    # explícitamente la recomendación de cPanel: crear/actualizar zona y routing
    # de correo en destino, conservando A, MX y TXT (SPF/DKIM/DMARC) locales.
    # --session fija SSH como transporte. La clave nunca se imprime ni se guarda.
    if /usr/local/cpanel/scripts/transfer_accounts_as_root \
      --host="$SOURCE_HOST" --user="$user" --sshkey="$SSH_IDENTITY" \
      --session='comm_transport=ssh' --enqueue='live_transfer=1' \
      --enqueue='update_dns_zone=1' 2>&1 | tee -a "$LOG_FILE"; then
      info "Trabajo de $user encolado. Revise WHM > Transfers > Review Transfers and Restores."
    else
      error "No se pudo encolar $user. No continúe sin revisar el log y WHM."
      confirm '¿Desea continuar con la siguiente cuenta pese al error?' || break
    fi
  done < "$ACCOUNTS_FILE"
  printf '=== Fin de encolado: %s ===\n' "$(date -Is)" | tee -a "$LOG_FILE"
  warn "No apague el origen. Manténgalo activo y vigile Exim, DNS y transferencias durante la retención."
}

# -----------------------------------------------------------------------------
# Validación posterior (sin autenticarse en buzones ni cambiar DNS)
# -----------------------------------------------------------------------------
validate_account() {
  title 'Validación básica de una cuenta ya completada'
  local user domain
  printf 'Introduzca el usuario sólo cuando WHM marque su transferencia como COMPLETED.\n'
  user=$(ask 'Usuario cPanel ya transferido')
  valid_user "$user" || { warn 'Usuario no válido.'; return; }
  printf 'Indique el dominio principal que responde por HTTP/HTTPS; no use http:// ni rutas.\n'
  domain=$(ask 'Dominio que se debe probar (ej.: ejemplo.com)')
  [[ -n $domain && $domain != *' '* ]] || { warn 'Dominio no válido.'; return; }

  # accountsummary confirma que el destino conoce la cuenta. || true permite
  # seguir mostrando los demás diagnósticos y evita que un filtro vacío la pare.
  printf '\n== Cuenta en destino ==\n'
  whmapi1 accountsummary user="$user" | egrep 'user:|domain:|ip:|suspended:' || true
  printf '\n== Zona DNS local del destino ==\n'
  whmapi1 dumpzone domain="$domain" | egrep 'name:|record:|address:|exchange:' || true
  printf '\n== HTTP/HTTPS contra la IP destino (sin esperar propagación DNS) ==\n'
  curl --connect-timeout 10 -sS -I --resolve "${domain}:80:${DEST_IP}" "http://${domain}/" | head -n 5 || true
  # -k sólo permite inspeccionar cabeceras aunque TLS aún no sea válido; no es
  # una aprobación del certificado. Compruébelo después desde una red externa.
  curl --connect-timeout 10 -ksS -I --resolve "${domain}:443:${DEST_IP}" "https://${domain}/" | head -n 5 || true
  printf '\n== Indicadores de Maildir y cola Exim del destino ==\n'
  [[ -d "/home/${user}/mail" ]] && find "/home/${user}/mail" -type f -name dovecot-uidlist | wc -l || true
  exim -bpc || true
  # Si antes de la transferencia se creó la copia DNS (flujo normal), comparar
  # ahora origen/destino y consultar los registros públicos sin modificarlos.
  verify_dns_after_transfer "$user"
  validate_account_operational_state "$user"
  cat <<'TEXT'

Pendiente obligatorio (manual y desde una red externa):
  1. Iniciar sesión IMAP 993 con un buzón real.
  2. Enviar por SMTP autenticado 587 y comprobar entrega externa.
  3. Enviar desde una cuenta externa y comprobar la recepción.
  4. Probar aplicación, base de datos, formularios, cron y SSL del dominio.
  5. Revisar la sesión como completada en WHM antes de declarar éxito.
TEXT
}

show_status() {
  title 'Estado y archivos de la sesión'
  printf 'Origen: %s (%s)\nDestino: %s\nDirectorio: %s\nLog: %s\n' "$SOURCE_HOST" "$SOURCE_IP" "$DEST_IP" "$WORKDIR" "$LOG_FILE"
  [[ -s $ACCOUNTS_FILE ]] && { printf '\nLista actual:\n'; nl -ba "$ACCOUNTS_FILE"; } || info 'No hay lista de cuentas todavía.'
  printf '\nCola Exim local: '; exim -bpc 2>/dev/null || printf 'no disponible\n'
  cat <<'TEXT'

Para el estado exacto de trabajos: WHM > Transfers > Review Transfers and
Restores. El asistente no intenta deducirlo por texto porque las sesiones cPanel
pueden permanecer en cola y el formato cambia entre versiones.
TEXT
}

# -----------------------------------------------------------------------------
# Bucle de menú principal
# -----------------------------------------------------------------------------
main() {
  [[ $(id -u) -eq 0 ]] || { error 'Ejecute este asistente como root en el servidor DESTINO.'; exit 1; }
  show_starting_guide
  setup_session
  while true; do
    title 'Menú principal'
    cat <<'TEXT'
Orden recomendado para una primera cuenta: 1 → 2 → 3 → 4 → 5 → 6 → 7 → 8.
No seleccione 7 si 2 no ha terminado sin bloqueantes y sin revisar complementos.

1) Ejecutar preflight (sin cambios)
2) Auditar compatibilidad origen ↔ destino (obligatorio; sin cambios)
3) Inventariar firewall, cron global, usuarios y servicios (sin cambios)
4) Migrar usuarios/grupos del SO no-cPanel (confirmación por usuario)
5) Inventariar cuentas del origen (sin cambios)
6) Seleccionar/revisar cuentas para un lote (sin cambios)
7) Encolar Live Transfer (CAMBIO EN PRODUCCIÓN)
8) Validar una cuenta finalizada (sin cambios)
9) Ver estado y archivos de esta sesión
0) Salir
TEXT
    case $(ask 'Seleccione una opción') in
      1) preflight ;;
      2) compatibility_audit ;;
      3) server_operational_inventory ;;
      4) migrate_os_identities ;;
      5) inventory ;;
      6) select_accounts ;;
      7) queue_transfers ;;
      8) validate_account ;;
      9) show_status ;;
      0) info "Sesión finalizada. Evidencias guardadas en $WORKDIR"; break ;;
      *) warn 'Opción no válida.' ;;
    esac
    read -r -p 'Pulse Enter para volver al menú...' _
  done
}

main "$@"
