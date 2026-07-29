# Runbook de migración: `origen1.abc.es` / `origen2.abc.es`

Este runbook acompaña al asistente [migracion-cpanel-interactiva.sh](scripts/migracion-cpanel-interactiva.sh). Ejecútelo una vez por origen, como `root`, desde el servidor destino correspondiente.

## 1. Alcance y principio de seguridad

La migración usa cPanel Live Transfer para mover cuentas, datos web, bases de datos, certificados, claves DKIM y correo. No use una copia `rsync` directa de `/home` como sustituto del Transfer Tool.

El asistente automatiza controles y encolado, pero no puede sustituir las pruebas de las aplicaciones de clientes ni cambiar DNS, PTR o IPs de un proveedor externo. No continúe si no puede volver atrás por cuenta.

## 2. Preparación previa

### T-7 días

- Crear un backup independiente y verificable de cada origen; restaurar como prueba al menos una cuenta no crítica.
- Identificar por cuenta: reseller, propietario, tamaño, dominios adicionales, IP dedicada, DNS/MX externos, DNSSEC, certificados, Mailman, cron, base de datos, Redis/Memcached, Git/deploy, montajes externos y aplicaciones con escritura intensa.
- Reducir TTL a 300 en DNS autoritativo para A/AAAA, MX, `mail`, `webmail`, `autodiscover` y NS que cambien. Si el DNS es externo, realice allí la modificación y conserve A, AAAA, TXT, CAA, SRV y verificaciones existentes.
- Elegir IP temporal nueva para cada destino. No reutilizar la IP de producción del origen durante la copia.
- Añadir la nueva IP saliente al SPF sin quitar la antigua. Configurar PTR/rDNS, hostname/HELO, DKIM y DMARC del destino. Comprobar que el proveedor no bloquea el puerto 25.

### Preparar el acceso SSH

En el destino:

```bash
install -d -m 700 /root/.ssh
ssh-keygen -t ed25519 -f /root/.ssh/cpanel-migration -C "migracion-cpanel"
```

Autorice el contenido de `/root/.ssh/cpanel-migration.pub` como una línea adicional de `/root/.ssh/authorized_keys` en el origen, o use `ssh-copy-id` si el acceso temporal lo permite. En el origen, compruebe permisos:

```bash
chmod 700 /root/.ssh
chmod 600 /root/.ssh/authorized_keys
```

Desde el destino, antes del cambio:

```bash
ssh -i /root/.ssh/cpanel-migration -o BatchMode=yes root@origen1.abc.es \
  'hostname -f; /usr/local/cpanel/cpanel -V'
```

Compare la identidad devuelta y la huella SSH con la consola del servidor o el proveedor. Mantenga una vía de consola abierta hasta que el acceso por clave esté probado.

### Preparar el destino

- Instalar cPanel/WHM licenciado en SO soportado, con hostname resoluble y una IP diferente a la de origen.
- Configurar backups, NTP, firewall y monitorización.
- Alinear antes del corte cPanel, MySQL/MariaDB, PHP/EA4/ALT PHP, extensiones PHP, CloudLinux y paquetes de servicio. No actualice los sitios ni el motor SQL durante la migración.
- No inicie `upcp`, `yum`/`dnf`, reinicios ni trabajos de mantenimiento mientras haya transferencia/restauración en curso.

## 3. Auditoría obligatoria del asistente

Inicie el asistente:

```bash
bash scripts/migracion-cpanel-interactiva.sh
```

Siga las instrucciones iniciales y use las opciones 1, 2 y 3 antes de inventariar cuentas. Use la opción 4 únicamente después de revisar el plan de usuarios y grupos.

La opción **2 — Auditoría de compatibilidad** guarda:

- `source.snapshot`: hechos recopilados del origen por SSH.
- `destination.snapshot`: hechos recopilados del destino.
- `compatibility-report.txt`: bloqueantes, avisos y propuestas de implantación.

Resuelva todos los **BLOQUEANTE** antes de seguir. La transferencia queda bloqueada por el asistente si hay una incompatibilidad crítica. Revise los **AVISO**, especialmente complementos, y escriba `REVISION_COMPLETA` sólo cuando haya confirmado su plan de implantación/prueba.

### Tratamiento de componentes ausentes

No copie binarios, directorios ni configuraciones de plugins desde el origen. Para cada componente indicado en el informe:

1. Identifique el proveedor y la licencia.
2. Confirme que existe una versión compatible con el SO, cPanel y arquitectura del destino.
3. Instale desde repositorio o instalador oficial del proveedor.
4. Active licencia y configure el componente para el destino; no reutilice secretos sin revisarlos.
5. Pruebe su función antes del piloto: backup/restauración, análisis antivirus, caché, WAF, WordPress, límites CloudLinux, etc.
6. Ejecute de nuevo la auditoría y conserve el informe final.

## 4. Piloto y lotes

1. Use **3 — Inventario global** y revise `SERVER-LEVEL-MIGRATION-PLAN.md`. Prepare primero firewall, servicios, usuarios de sistema y cron global que sean necesarios para el piloto.
2. Si hay usuarios no-cPanel necesarios para las aplicaciones, use **4 — Migrar usuarios/grupos del SO**. Revise identidad, UID/GID y home; confirme cada usuario y copie el home sólo si corresponde.
3. Use **5 — Inventario de cuentas** y guarde/revise la lista y tamaños de cuentas.
4. Use **6 — Selección** y elija un piloto pequeño sin MX/DNS externo, IP dedicada ni actividad crítica.
5. Avise al cliente, congele despliegues y anote los valores DNS/MX/SPF previos.
6. Use **7 — Encolar Live Transfer**. Confirme la ventana, escriba `MIGRAR` y elija `E` sólo para la cuenta que deba migrarse ahora. Antes de encolarla, el asistente exporta zona DNS, cron y grants de BBDD, y solicita `update_dns_zone=1` para que cPanel cree/actualice la zona y el routing de correo en destino.
7. Espere a que WHM muestre la sesión como completada en **Transfers → Review Transfers and Restores**. No reencole ni restaure de nuevo una cuenta que siga en curso.
8. Use **8 — Validar** para controles contra la IP destino, DNS, cron y grants, y complete las pruebas manuales indicadas abajo.
9. Corrija cualquier error antes de un segundo piloto o lote. Transfiera resellers antes de sus cuentas dependientes.

## 5. Validación obligatoria por cuenta

El asistente sólo hace controles básicos. Antes de declarar una cuenta correcta, valide:

- HTTP y HTTPS, contenido, redirecciones y certificado desde Internet.
- Aplicación, inicio de sesión, formularios, subida de archivos, tareas cron y conexión a la base de datos.
- IMAP 993 con un buzón real.
- SMTP autenticado 587 con envío a una dirección externa.
- Recepción desde una dirección externa y presencia del mensaje en el buzón correcto.
- Cola Exim y logs en ambos lados: `exim -bpc`, `/var/log/exim_mainlog` y `exigrep` cuando sea necesario.
- DNS público: A/AAAA, MX, SPF, DKIM, DMARC, autodiscover y cualquier CAA/SRV requerido.
- Funciones de plugins y complementos usados por la cuenta.
- Crontab del usuario: compare el `diff` generado; si el crontab no llegó, revise primero rutas y ejecute la restauración opcional sólo si sustituir el crontab actual es correcto.
- Usuarios/grants MySQL/MariaDB: revise el `diff`, pruebe la conexión real de la aplicación y use `restoregrants` únicamente para BBDD que pertenecen a esa cuenta y no colisionan con otras.

Al usar **6 — Validar**, revise además los ficheros `dns-source/<usuario>/` y `dns-destination/<usuario>/` dentro del directorio que muestra el asistente. Deben conservarse la zona origen completa y el extracto `critical-records.txt` con SPF, DKIM, DMARC, MX, CAA y SRV. El asistente detecta que un tipo de registro crítico presente en origen no exista en destino; compare el contenido antes de cerrar la cuenta, ya que una clave DKIM puede ser distinta pero válida tras la migración.

No avance el lote si falla correo, aplicación, base de datos, SSL, DNS o el componente de seguridad/backup del cliente.

## 6. Excepciones: plan individual requerido

- **MX externo:** Live Transfer no modifica el MX. Configure el routing de correo en destino y pruebe entrega desde el proveedor externo.
- **DNS externo o DNSSEC:** preserve todos los registros y coordine cambios con el proveedor autoritativo/registrador. El asistente no puede publicar allí sin una integración y credenciales explícitas; aplique los extractos y zona exportada de la sesión, preservando también registros no cPanel. Para DNSSEC, coordine DS y claves con el registrador; no genere ni sustituya claves a ciegas.
- **IP dedicada, allowlists o comercio:** permita ambas IPs durante el solape y coordine cambio con pasarela, banco, API y proveedor.
- **Bases de datos con alta escritura:** programe mantenimiento breve, replicación o una sincronización final controlada.
- **Redis, Memcached, sockets, colas, mounts o despliegue Git:** reconstruya estos servicios y documente su procedimiento; no se incluyen automáticamente en la cuenta cPanel.
- **Clientes configurados con IP:** cámbielos a `mail.dominio` antes del corte. SMTP no se cubre mediante proxy Dovecot.
- **Calendarios/contactos y versiones cPanel antiguas:** compruebe su compatibilidad antes de migrar y pruebe datos reales.

## 7. Firewall, cron de sistema, usuarios y servicios

El asistente genera `SERVER-LEVEL-MIGRATION-PLAN.md` y los archivos de comparación en `server-state/`. No trate estos elementos como datos de una cuenta cPanel.

- **Firewall:** compare iptables, nftables, firewalld y CSF. Construya reglas equivalentes para la red nueva; mantenga consola del proveedor y una sesión SSH antes de aplicar. Permita administración, web, correo y DNS si corresponde. No copie el fichero completo del origen.
- **Cron de sistema:** migre sólo tareas propias de la organización. No duplique `upcp`, backups, monitorización, facturación o tareas que puedan enviar correo/ejecutar procesos dos veces.
- **Usuarios de sistema:** cree usuarios no-cPanel uno a uno con UID, grupos, home, shell y privilegios mínimos. Nunca copie `/etc/passwd`, `/etc/shadow` o claves privadas completas.
- **Migración guiada de identidades:** la opción 4 crea cuentas no-cPanel con contraseña bloqueada y conserva UID/GID/grupos. La copia opcional de home usa `rsync` sin `--delete` y conserva ACL/xattrs. Restablezca contraseñas mediante canal seguro; revise cada fichero `sudo-<usuario>.txt` y use `visudo` para cualquier privilegio administrativo.
- **Servicios cPanel/WHM:** use Transfer Tool → Service Configurations para AutoSSL, Backups, `whmconf`, Database Server, EasyApache, Exim, GreyList, Hulk, ModSecurity y temas; analice los bloqueos de WHM antes de copiar. Revise PHP-FPM por dominio manualmente porque no se aplica automáticamente.

## 8. Retención, reversión y cierre

Mantenga el origen activo al menos 48 horas; para correo, siete días es más prudente. Durante ese periodo, vigile ambos Exim, DNS y logs. No elimine cuentas, copias, licencias ni el servidor origen.

Si una cuenta falla y debe revertirse, detenga el avance del lote, documente la causa y restaure sus DNS A/MX previos. La suspensión/proxy de Live Transfer se gestiona desde WHM en el origen; aplique reversión sólo a la cuenta afectada y confirme correo y web antes de anunciarla.

Tras el periodo de retención y validación completa:

1. Si las IP son portables, coordine el movimiento final exclusivamente con el proveedor y compruebe rutas/bindings; no active una IP simultáneamente en dos servidores.
2. Suba TTL a un valor normal, por ejemplo 3600.
3. Retire la IP antigua del SPF sólo cuando haya dejado de enviar correo.
4. Confirme backups restaurables del destino y obtenga aprobación de cierre.
5. Cancele servidor y licencias del origen únicamente al final.
