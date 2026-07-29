# Migración cPanel/WHM: `origen1.abc.es` y `origen2.abc.es`

Este proyecto proporciona un asistente único para migrar cuentas cPanel —web, bases de datos y correo— desde cada origen a su servidor destino nuevo. Los nombres son anónimos:

- `origen1.abc.es`: CloudLinux 8.10 / cPanel 130.
- `origen2.abc.es`: CloudLinux 7.9 / cPanel 110.

Ejecute una sesión independiente en el destino asignado a cada origen. No mezcle cuentas de ambos orígenes en la misma sesión.

## Punto de entrada

Como `root` en el servidor destino:

```bash
bash scripts/migracion-cpanel-interactiva.sh
```

El asistente no solicita ni guarda contraseñas. Crea un directorio privado por sesión en `/root/cpanel-migration-<origen>-<fecha>` con inventario, snapshots de compatibilidad e informe de auditoría.

## Antes de ejecutar

El propio asistente muestra los pasos, pero éstos son los requisitos esenciales:

1. Crear en el destino una clave SSH exclusiva y autorizar su clave pública para `root` en el origen. Mantenga acceso de consola al origen hasta probar la nueva clave.
2. Preparar el destino con cPanel/WHM licenciado, hostname resoluble, backup, firewall y una IP temporal distinta a la IP actual del origen.
3. Con al menos siete días de antelación, bajar a 300 segundos el TTL de los registros que vayan a cambiar: A/AAAA, MX, `mail`, `webmail`, `autodiscover` y NS si aplica.
4. Antes de la ventana, publicar la IP saliente nueva junto a la antigua en SPF y configurar PTR/rDNS, HELO y DKIM del destino.
5. Disponer de backup restaurable y plan de reversión por cuenta. No planifique actualizar aplicaciones, MySQL/MariaDB o PHP como parte del mismo corte.

Ejemplo de preparación de clave en el destino:

```bash
install -d -m 700 /root/.ssh
ssh-keygen -t ed25519 -f /root/.ssh/cpanel-migration -C "migracion-cpanel"
ssh-copy-id -i /root/.ssh/cpanel-migration.pub root@origen1.abc.es
ssh -i /root/.ssh/cpanel-migration -o BatchMode=yes root@origen1.abc.es \
  'hostname -f; /usr/local/cpanel/cpanel -V'
```

Compare la huella SSH del primer acceso con la que muestra la consola o el proveedor. Si cambia de forma inesperada, detenga la operación.

## Flujo guiado

El menú se usa en este orden para un primer piloto:

1. **Preflight:** valida root, Transfer Tool, hostname, SSH, `skip-name-resolve` y espacio mínimo.
2. **Auditoría de compatibilidad:** compara origen y destino y bloquea la migración ante incompatibilidades críticas.
3. **Inventario global:** guarda firewall, cron de sistema, usuarios no-cPanel, servicios habilitados y puertos de ambos servidores, y genera un plan de migración revisable.
4. **Usuarios/grupos del SO:** crea de forma confirmada usuarios no-cPanel, grupos, UID/GID y grupos suplementarios; puede sincronizar su home preservando permisos, ACL y atributos.
5. **Inventario de cuentas:** recopila cuentas, propietario, dominio principal, tamaño, plan y suspensión desde el origen.
6. **Selección:** elija una cuenta piloto de bajo riesgo. No seleccione cuentas especiales sin plan individual.
7. **Live Transfer:** antes de cada cuenta guarda DNS, cron y grants de BBDD del origen; requiere auditoría superada, revisión de componentes, doble confirmación y la palabra `MIGRAR`.
8. **Validación:** se usa sólo cuando WHM marque la transferencia como completada; verifica DNS, cron y permisos MySQL/MariaDB, además de las comprobaciones web/correo.
9. **Estado:** muestra archivos de la sesión y la cola Exim local.

El comando de transferencia sólo encola el trabajo. Compruebe el resultado en **WHM → Transfers → Review Transfers and Restores** antes de validar o continuar el lote.

## Qué valida la auditoría

La auditoría recopila snapshots de ambos sistemas y bloquea Live Transfer si detecta, entre otros, estos casos:

- Arquitectura de destino no compatible, cPanel destino anterior al origen o SELinux activo.
- Motor o versión mayor/menor de MySQL/MariaDB distintos.
- Actualización `upcp` en curso, Perl no detectado o espacio insuficiente.
- Versiones PHP EA4/ALT PHP del origen ausentes en destino.
- Servicios críticos inactivos en destino (`cpanel`, `httpd`, `exim`, `dovecot`) o cPanel inactivo en origen.
- Una cuenta del lote que ya existe en el destino.

También compara plugins AppConfig, paquetes de seguridad, backup y caché, módulos EasyApache y paquetes ALT PHP. Cada ausencia genera una recomendación para implantarla de manera segura —por ejemplo, Imunify, JetBackup, WP Toolkit, CloudLinux, ClamAV, CSF/LFD, Redis/Memcached o Nginx/Varnish— y exige confirmar la revisión escribiendo `REVISION_COMPLETA`.

Los complementos de terceros no se instalan ni se copian automáticamente: requieren licencia, repositorio oficial y validación explícita para el SO y cPanel del destino. Copiar sus directorios desde el origen puede dejar servicios rotos o sin licencia.

## Cron, bases de datos y configuración global

Para cada cuenta que se encola, el asistente guarda el crontab y los usuarios/grants MySQL/MariaDB asociados. Tras completar la transferencia los compara con el destino. Si hay discrepancias, muestra el `diff` y ofrece dos reparaciones deliberadamente confirmadas:

- `RESTABLECER_CRON`: reemplaza el crontab del usuario destino por la copia previa. Revise las rutas y evite ejecutar una tarea dos veces.
- `RESTAURAR_GRANTS`: ejecuta la utilidad cPanel `restoregrants` para reconstruir los grants de las BBDD que pertenecen a la cuenta. Pruebe después la aplicación.

La opción 3 crea `SERVER-LEVEL-MIGRATION-PLAN.md` con los inventarios de firewall (iptables/nftables/firewalld/CSF), cron global, usuarios UID ≥1000, servicios habilitados y puertos. No aplica estas configuraciones automáticamente: una regla de firewall o cron de sistema del origen puede contener IPs, interfaces, claves o tareas que no son válidas en destino. El plan indica qué revisar y cómo aplicarlo de forma controlada.

La opción 4 migra únicamente usuarios de SO no-cPanel con UID ≥1000 detectados en el inventario. Pide `MIGRAR_USUARIO` para cada identidad, conserva UID/GID y grupos suplementarios, y deja la contraseña bloqueada. Para cada home permitido pide una segunda confirmación `COPIAR_HOME` antes de ejecutar una sincronización sin borrado que preserva dueño, modos, ACL y atributos extendidos. No copia hashes de `/etc/shadow` ni `sudoers`; estos privilegios deben revisarse y aplicarse manualmente con `visudo`.

Para configuraciones globales gestionadas por cPanel use **WHM → Transfers → Transfer Tool → Service Configurations** y revise los bloqueos antes de copiar: AutoSSL, Backups, `whmconf`, Database Server, EasyApache, Exim, GreyList, Hulk, ModSecurity y temas. Los perfiles PHP-FPM por dominio requieren revisión manual después de transferir.

## Política de continuidad para web y correo

Use la IP temporal del destino durante la transferencia. El asistente solicita explícitamente a cPanel `update_dns_zone=1`, exporta la zona completa del origen antes de cada cuenta y, después de completarla, compara la presencia de SPF, DKIM y DMARC en el destino. Conserva también extractos de MX, CAA y SRV, y consulta TXT/MX/NS públicos cuando dispone de `dig`.

Los ficheros quedan bajo `dns-source/<usuario>/` y `dns-destination/<usuario>/` dentro del directorio de sesión. Esto permite reconstruir o revisar todos los registros, no sólo los de correo.

La automatización tiene un límite importante: si los NS públicos están en Cloudflare, el registrador u otro DNS externo, el servidor cPanel no tiene autoridad ni credenciales para publicar cambios allí. En ese caso aplique manualmente los registros de `*.critical-records.txt` y compare también la zona exportada; no reemplace una zona externa completa sin preservar sus registros propios.

No apague ni cancele el origen al terminar:

- Manténgalo activo al menos 48 horas; se recomiendan 7 días para correo.
- Vigile colas y trazas Exim de ambos lados, DNS global, web, SSL, bases de datos, IMAP y SMTP autenticado.
- El proxy cubre HTTP y Dovecot; SMTP no es un proxy genérico. Por eso el origen debe seguir aceptando/encolando correo durante la retención.
- Sólo después de validar todos los dominios, coordine con el proveedor un posible cambio definitivo de IP. No hay un script genérico seguro para mover IPs públicas entre proveedores.

## Documentación complementaria

[RUNBOOK.md](RUNBOOK.md) contiene la lista operativa de preparación, ventana de cambio, validación, reversión y cierre. Los scripts numerados de `scripts/` se conservan como referencia técnica; el flujo normal usa únicamente `migracion-cpanel-interactiva.sh`.
