DXWEB Y DXWEB ADMIN - INSTALACIÓN, ACTUALIZACIÓN Y RECUPERACIÓN
================================================================
Manual operativo en español.
Revisión: 30 de diciembre de 2026 (motor v0.60, menú v0.12; espera del health check, comprobación de puertos).

ÍNDICE
------
  1. Objeto, arquitectura y alcance
  2. Archivos, requisitos y preparación
     2.1. Comprobaciones iniciales y conceptos básicos
  3. Menú principal y orden de trabajo
  4. Elección del despliegue desde el menú
     4.1. Primera instalación directa HTTP
     4.2. HTTPS directo
     4.3. Nginx HTTP o HTTPS
     4.3.1. Nginx remoto (configuración manual)
     4.4. Actualización y gestión de una sola aplicación
     4.5. Ciclo de vida y actualizaciones de servicios
     4.6. Recopilación de métricas (DXWeb Admin)
     4.7. Cambio de configuración existente y migración
  5. Cloudflare Turnstile: obtención y configuración de claves
     5.1. Obtención de las claves
     5.2. Guardado y activación desde el menú
     5.3. Comprobación funcional de Turnstile
  6. Comprobaciones y pruebas de seguridad
     6.1. Estado, arranque, parada y reinicio individual
     6.2. Pruebas desde el navegador
     6.3. Pruebas con curl
     6.4. Comprobación funcional y lista de verificación
  7. Recuperación desde el menú
  8. Referencia técnica: modos, puertos y configuración
     8.1. Modos y puertos
     8.2. Variables de configuración y puertos
     8.3. Direcciones de escucha y de acceso
  9. Registros y diagnóstico
 10. Ejemplos técnicos de systemd
 11. Limitaciones y seguridad
     11.1. Firewall, red y responsabilidades del SYSOP
  A. Referencia técnica del motor (no es el procedimiento normal)

1. OBJETO, ARQUITECTURA Y ALCANCE
---------------------------------
Este es el manual de instalación y gestión para el SYSOP. El único
punto de entrada interactivo documentado es:

  cd /spider
  perl dxweb/dxweb-menu.pl

El menú utiliza internamente dxweb/dxweb-manager.pl, motor transaccional
que planifica, instala, consulta el estado y recupera configuraciones.
El SYSOP no necesita ejecutar directamente ese motor. El menú NO copia
ni actualiza el código de las aplicaciones: DXWeb y DXWeb Admin forman
parte del árbol Git de DXSpider.

DXWeb y DXWeb Admin son aplicaciones independientes: pueden instalarse,
configurarse y gestionarse por separado o conjuntamente. DXWeb es la
interfaz de usuario; DXWeb Admin es la de administración y supervisión.
No es obligatorio instalar ambas. Sus funciones de clúster requieren
un DXSpider compatible y disponible. Instalar las webs no es instalar
DXSpider. Las versiones verificadas en el pasado no identifican las
versiones actuales; consúltelas en el nodo real.

Turnstile protege el inicio de sesión en ambas aplicaciones y el
registro público en DXWeb cuando está habilitado y bien configurado.
No sustituye contraseñas ni autorización de SYSOP.

El gestor configura DOS arquitecturas de referencia para cada aplicación:

  A. Acceso directo, sin Nginx (no necesita Docker).
  B. Proxy inverso Nginx en el mismo servidor que las aplicaciones.

Cada arquitectura admite HTTP o HTTPS y los puertos públicos elegidos
en el menú. No son cuatro arquitecturas distintas. También se admite
Nginx remoto mediante confianza explícita en las aplicaciones (4.3.1).
Cualquier otra variante (otro proxy, subrutas, balanceadores, cambios
manuales de direcciones de escucha, etc.) es responsabilidad del SYSOP,
incluidas seguridad, mantenimiento y validación. Los ejemplos no
garantizan la compatibilidad con todas las redes.

2. ARCHIVOS, REQUISITOS Y PREPARACIÓN
-------------------------------------
  /spider/dxweb/dxweb-menu.pl              Interfaz del SYSOP
  /spider/dxweb/dxweb-manager.pl           Motor interno
  /spider/dxweb/tools/turnstile-config.pl  Configuración Turnstile
  /spider/INSTALL_DXWEB.es                 Este manual
  /spider/INSTALL_DXWEB.en                 Manual en inglés
  /spider/dxweb/                           Aplicación DXWeb
  /spider/dxweb-admin/                     Aplicación DXWeb Admin

El instalador dxweb/install.pl copia un árbol fuente a otro destino
y conserva el anterior; NO es el procedimiento habitual de gestión
de servicios ni de actualización del código integrado en /spider.
El diagrama en español está en:
  /spider/dxweb/docs/DXWeb_Configuration_ES.png
Para los tres escenarios de confianza en proxies, consulte también:
  /spider/dxweb/docs/DXWeb_Proxy_Configuration_ES.png
Compruebe los puertos antes de usarlo para un despliegue concreto.

Como root en el servidor DXSpider:

  cd /spider || exit 1
  ls -ld dxweb dxweb-admin
  perl -c dxweb/dxweb-menu.pl
  perl -c dxweb/dxweb-manager.pl
  perl -c dxweb/tools/turnstile-config.pl
  systemctl cat dxspider.service
  systemctl cat dxweb.service
  systemctl cat dxweb-admin.service

Las dos últimas unidades pueden no existir en la primera instalación.
El motor conserva la identidad de servicios existentes o intenta
heredarla de DXSpider. El menú permite indicar otro usuario y grupo.
Compruebe antes que existen:

  id sysop
  getent group spider

Son ejemplos; no todos los sistemas usan sysop:spider. No cambie la
identidad existente sin verificar acceso al código y datos operativos.
No modifique recursivamente propietario ni permisos bajo /spider.

2.1. COMPROBACIONES INICIALES Y CONCEPTOS BÁSICOS
------------------------------------------------
Ejecute los comandos en una terminal Linux del servidor DXSpider como
root, salvo que se indique otro equipo. No los introduzca en la consola
radio de DXSpider. Si administra mediante SSH, abra esa sesión antes.

  cd /spider || exit 1
  pwd -P
  git branch --show-current
  git status --short
  command -v perl systemctl curl ss openssl
  ls -l /usr/bin/setpriv
  systemctl is-active dxspider.service
  ss -lntp | grep -E ':(7380|7381|7480|7481|27754)\b'

pwd -P muestra la ruta física aunque /spider sea un enlace simbólico.
No continúe si apunta a otra instalación. git status muestra cambios
locales: no los descarte ni cambie de rama para instalar las webs.
Si falta una herramienta, instálela mediante el procedimiento habitual
de su distribución Linux. Consulte Guia_DXS_ES para requisitos de
DXSpider y dependencias Perl. Una comprobación sintáctica correcta no
demuestra que estén disponibles todas las dependencias de ejecución.
La instalación requiere /usr/bin/setpriv; HTTPS requiere además openssl.
El motor usa setpriv para comprobar el acceso como cuenta del servicio. Si
falta setpriv, el plan ejecutado como root se detiene con «Required tool
missing»; si no puede asumirse la identidad del servicio, con «Cannot
switch to service identity». En ambos casos no se modifica nada.
Las dos aplicaciones usan signatures de Mojolicious, por lo que los
mínimos de DXSpider que indica la guía no garantizan que DXWeb funcione.
La validación registrada usó Mojolicious 9.49 (apéndice B); no se ha
establecido un mínimo para DXWeb.
Nginx requiere una instalación Nginx compatible y operativa; HTTPS
requiere certificados y claves existentes. El acceso directo no
requiere Nginx.

Si DXSpider no está activo o no escucha en el puerto técnico esperado,
resuelva primero ese problema. Es normal que los puertos web aún no
existan en una primera instalación. Si están ocupados, identifique el
proceso con ss; no detenga procesos desconocidos.

En las preguntas del menú, el valor entre corchetes es la propuesta.
Pulse Enter para aceptarla. Lea siempre la pregunta: la propuesta puede
proceder de una instalación anterior y no ser el valor de fábrica.
Plan es una simulación (dry-run); Apply modifica la configuración.
No confirme si alguna diferencia no está clara.

3. MENÚ PRINCIPAL Y ORDEN DE TRABAJO
------------------------------------
El comando de la sección 1 presenta:

  1. DXWeb
  2. DXWeb Admin
  3. Both applications (ambas aplicaciones)
  4. Cloudflare Turnstile
  5. Rollback (recuperación, simulación previa)
  6. Exit (salir)

Las opciones 1, 2 y 3 ofrecen un submenú:
  1. Service status (estado del servicio)
  2. Plan / install / update (planificar, instalar o actualizar)
  3. Back (volver)

Secuencia para una primera instalación:
  A. Verificar requisitos y código presente bajo /spider.
  B. Elegir 1, 2 o 3 según las aplicaciones que se quieran instalar.
  C. Elegir 2, modo de acceso y esquema; revisar el plan.
  D. Confirmar Apply SOLO si el plan es correcto.
  E. Configurar Turnstile si se desea, mediante la opción principal 4.
  F. Comprobar servicios en la opción 1 del submenú y probar las webs.

Para actualizar: primero actualice el código con el procedimiento
normal del repositorio; abra el menú, seleccione el componente, revise
el plan y aplíquelo. El menú gestiona configuración y servicios, no Git.

4. ELECCIÓN DEL DESPLIEGUE DESDE EL MENÚ
----------------------------------------
En Plan / install / update el menú pregunta:

  Access: 1 Direct, 2 Nginx
  Scheme: 1 HTTP, 2 HTTPS
  DXWeb public port (existing configuration) [7380]
  DXWeb Admin public port (existing configuration) [8381]

8381 es un ejemplo de puerto personalizado existente, NO el valor
predeterminado. En una instalación nueva lo habitual es 7380 (DXWeb)
y 7381 (DXWeb Admin). Solo se solicitan los puertos de las aplicaciones
seleccionadas. Cada pregunta muestra el puerto público propuesto y su
origen: configuración existente o valor predeterminado. Enter acepta
el valor mostrado. En Nginx, el puerto público se lee del proxy
administrado, no del backend. Los puertos deben ser enteros entre 1 y
65535, distintos de otros listeners gestionados y estar disponibles.
Como root, el plan comprueba sockets TCP en escucha; la instalación
repite la comprobación antes de modificar archivos. Puede reutilizarse
el puerto propio del servicio gestionado.
Como root, el plan comprueba además, como cuenta del servicio y sin
ejecutar las aplicaciones: que puede asumirse la identidad, que VERSION y
los fuentes de las aplicaciones son legibles, que se encuentran los módulos
Perl que nombran sus líneas «use» (los del árbol y los instalados) y, en
HTTPS directo, que certificado y clave son legibles. Muestra PREFLIGHT OK.
Sin root muestra PREFLIGHT SKIPPED y estas comprobaciones no se hacen.
El plan nunca modifica archivos, permisos, configuración ni servicios.
El plan no compila las aplicaciones, por lo que no detecta errores de
sintaxis ni una versión de módulo demasiado antigua. Apply sí: ejecuta
perl -c sobre cada aplicación como cuenta del servicio, con los valores
Environment= de la unidad, y se detiene antes de modificar nada si falla.
El intérprete de Perl de estas comprobaciones y de los servicios es
/usr/bin/perl salvo que el motor se ejecute con --perl RUTA (motor v0.58;
véase el apartado A). RUTA debe ser una ruta absoluta a un fichero
ejecutable, sin «..»; si no, el motor se detiene antes de hacer nada. La
opción afecta a la línea ExecStart de las unidades de servicio y a las
comprobaciones del servicio (la de módulos del plan y el perl -c de
apply). El menú no la solicita.
En modo directo, el puerto seleccionado se configura en systemd; en
Nginx es el público y los puertos internos 7480/7481 siguen en loopback.
Al actualizar, conserve el modo de acceso existente. En modo directo,
los puertos bajos requieren permiso para abrirlos.

Si selecciona HTTPS, el menú solicita hostname público, certificado
y clave privada existentes. Comprueba rutas y existencia antes de
pasar el plan al motor, que verifica vigencia, coincidencia de clave
y certificado y cobertura del hostname. No emite certificados.

El menú muestra las cuentas detectadas de DXSpider, DXWeb y DXWeb
Admin y propone usuario y grupo, indicando el origen de cada valor:

  1. Usar usuario/grupo propuestos (se muestra user:group).
  2. Especificar explícitamente otro usuario y grupo.

Los servicios web existentes seleccionados tienen prioridad sobre
DXSpider. Si no puede detectarse una identidad común válida, indíquela
explícitamente o cancele y configure cada aplicación por separado.
Los valores aceptados se pasan explícitamente al plan y a la instalación.
La consulta de solo lectura --action defaults comparte la lógica del
motor. Para Turnstile se requiere un grupo de lectura común (sección 5).

El motor realiza primero una simulación. El menú solo aplica después
de la confirmación explícita del SYSOP. Si falla el plan no ofrece
Apply. La instalación puede crear o actualizar servicios, configurar
Nginx si se seleccionó y reiniciar los servicios afectados.
Tras reiniciar, el motor espera hasta 60 segundos, reintentando cada segundo,
a que cada servicio responda en su URL de versión con la versión esperada
(motor v0.59 y posteriores; un servicio activo que aún no escucha, como ocurre con Admin,
ya no es un fallo). Solo si se agota el tiempo, o un servicio queda en estado
failed, se declara el fallo de la instalación y actúa la recuperación
automática, como antes.
Antes de cambiar nada, el motor comprueba que los puertos TCP que va a usar
están libres. Se acepta un puerto ocupado por el servicio que se está
actualizando (el propio servicio o cualquiera de sus procesos hijos, según
su grupo de control de systemd; motor v0.60); un puerto ocupado por
cualquier otro proceso detiene la instalación antes de modificar nada.
Los nuevos servicios seleccionados se arrancan y habilitan al terminar;
no es necesario iniciarlos manualmente. Las actualizaciones conservan
el estado intencionadamente parado o deshabilitado de los existentes.
El resumen final muestra puerto público, estado, arranque automático,
comprobación HTTP y URL. Sin hostname especificado, muestra preferentemente
la IPv4 de la interfaz de la ruta predeterminada, excluyendo redes de
contenedores y auxiliares; sin ruta predeterminada, identifica interfaces
LAN elegibles. Si no detecta una IPv4 adecuada, muestra SERVER_IP.
El acceso externo depende de firewall y rutas. Distingue servicios
arrancados y parados, muestra el código HTTP real de las comprobaciones
e indica cuando no hay que arrancar nada.
Después de aplicar, el menú espera Enter antes de volver; los códigos
de salida se muestran solo si hay error. La comprobación HTTP no valida
login ni comunicación con DXSpider. Si cambia el puerto interno de
DXWeb, se actualiza cuando procede la referencia en Admin ya instalado,
conservando su listener y estado. Si un drop-in de systemd sobrescribe
listeners o identidad, debe reconciliarse antes de usar el instalador;
este no lo elimina silenciosamente. Los drop-ins se leen en el orden en
que los aplica systemd: con el mismo nombre de fichero prevalece /etc
sobre /run y /run sobre /usr/lib, y los ficheros resultantes se aplican
por orden de nombre; un enlace a /dev/null enmascara un fichero. Un drop-in
que contradice la confianza del nuevo modo, o cuyos ajustes de confianza
no pueden verificarse, detiene el plan (vea 8.2).

4.1. PRIMERA INSTALACIÓN DIRECTA HTTP
-------------------------------------
Caso base recomendado, sin Nginx. Seleccione 3 (ambas), submenú 2,
Direct y HTTP, e identidad detectada o explícita según proceda.
Revise el plan y confirme. Para una sola web, elija 1 o 2.

Ejemplo completo de instalación de ambas aplicaciones:
  cd /spider || exit 1
  perl dxweb/dxweb-menu.pl
  - Menú principal: 3 (Both applications).
  - Submenú: 2 (Plan / install / update).
  - Access: 1 (Direct).
  - Scheme: 1 (HTTP).
  - DXWeb public port: aceptar 7380 si es el valor deseado.
  - DXWeb Admin public port: aceptar 7381 si es el valor deseado.
  - Revisar usuario y grupo. Elegir 1 si son correctos; elegir 2 e
    indicar cuentas existentes cuando corresponda.
  - Leer todo el plan. Si es correcto, responder 1 a
    Apply installation/update?; responder 2 para cancelar.
  - Pulsar Enter al terminar y seleccionar Service status.
  - Realizar las comprobaciones de la sección 6.

Si solo necesita DXWeb elija 1 en el menú principal; para Admin, 2.
El menú solicita únicamente puertos de componentes seleccionados.
Algunas funciones de Admin que consultan DXWeb requieren que DXWeb
esté disponible. No habilite Turnstile hasta disponer de claves y
hostnames correctos; consulte la sección 5.

4.2. HTTPS DIRECTO
-------------------
Seleccione 1, 2 o 3, submenú 2, Direct y HTTPS. Indique un nombre DNS,
certificado y clave existentes. TLS termina en las propias aplicaciones.
Compruebe que el certificado cubre el hostname.
El menú solicita Public hostname, Absolute certificate path y Absolute
private key path. Introduzca rutas absolutas reales; no use literalmente
las rutas de ejemplo. El navegador debe usar el hostname cubierto por
el certificado y confiar en su emisor. No use la IP ni localhost con
HTTPS si el certificado no cubre esa identidad. Si el plan rechaza un
certificado, corríjalo antes de aplicar; no eluda TLS.

Limitación actual (HTTPS directo y con Nginx): el certificado y la clave
deben ser ficheros regulares, no enlaces simbólicos. En HTTPS directo, la
cuenta del servicio debe poder leer ambos; el plan lo comprueba cuando se
ejecuta como root (sin root se omite).
Recomendación: si su herramienta de certificados publica enlaces, use
copias en una ruta estable, mantenga restringida la clave privada y
actualice las copias al renovar.

4.3. NGINX HTTP O HTTPS
------------------------
El siguiente procedimiento del menú configura únicamente Nginx local.
Para Nginx en otro servidor, consulte 4.3.1. No se cubren subrutas.
Antes de instalar:

  nginx -t
  ls -la /etc/nginx/sites-enabled/
  mkdir -p /root/dxweb-nginx-backup
  cp -a /etc/nginx/nginx.conf /root/dxweb-nginx-backup/
  cp -a /etc/nginx/sites-available /root/dxweb-nginx-backup/
  cp -a /etc/nginx/sites-enabled /root/dxweb-nginx-backup/

Seleccione Nginx en el submenú y HTTP o HTTPS. Para HTTPS, indique
hostname, certificado y clave (vea la limitación de ficheros en 4.2).
El motor usa:
  /etc/nginx/sites-available/dxweb-installer.conf
  /etc/nginx/sites-enabled/dxweb-installer.conf (enlace)
Genera proxies a los puertos internos 7480 y 7481, incluyendo Upgrade
para WebSocket y cabeceras de proxy. No confíe en cabeceras de clientes.
No elimine sitios ajenos ni fuerce la instalación ante incompatibilidades
(por ejemplo un dxweb.conf existente). Para la primera instalación Nginx
se recomienda elegir ambas aplicaciones. En una actualización parcial
puede conservar el otro bloque si reconoce exactamente la configuración
gestionada.

Recorrido: opción principal 1/2/3, submenú 2, Access 2 (Nginx),
Scheme 1 (HTTP) o 2 (HTTPS), puertos públicos y Public hostname.
El hostname se pide también en HTTP. Al seleccionar ambas aplicaciones
en una operación se solicita un hostname y, en HTTPS, un certificado
y una clave. Los puertos distinguen las dos URL. Si desea hostnames
diferentes, planifique por separado y revise el plan. Para HTTPS
proporcione las rutas de certificado y clave. Revise identidad, plan y
confirmación como en 4.1. Verifique Nginx y backends según 6.2 y 6.3.
No exponga 7480/7481 externamente. El ejemplo supone la estructura
sites-available/sites-enabled; otras requieren adaptación por el SYSOP.

4.3.1. NGINX REMOTO (CONFIGURACIÓN MANUAL)
------------------------------------------
Ambas aplicaciones admiten DXWEB_TRUSTED_PROXIES, lista explícita de
IP exactas de los proxies TCP inmediatos autorizados. El gestor sigue
configurando únicamente Nginx local. Para Nginx en otra máquina:
  /spider/dxweb/docs/DXWeb_Remote_Proxy_ES.txt
  /spider/dxweb/docs/DXWeb_Proxy_Configuration_ES.png
  /spider/dxweb/examples/dxweb-remote-proxy.conf.example
  /spider/dxweb/examples/dxweb.service.remote-proxy.conf.example
  /spider/dxweb/examples/dxweb-admin.service.remote-proxy.conf.example
Los ejemplos documentan direcciones de escucha, puertos, configuración
systemd de cada aplicación, cabeceras, firewall y pruebas WebSocket.
La conexión técnica a DXSpider (normalmente 127.0.0.1:27754) sigue local.

4.4. ACTUALIZACIÓN Y GESTIÓN DE UNA SOLA APLICACIÓN
---------------------------------------------------
Seleccione DXWeb o DXWeb Admin. Conserve modo, esquema, hostname y
certificados de la instalación operativa; revise diferencias del plan.
No mezcle Direct y Nginx sin migración. Actualizar Git es un paso
separado. No necesita reiniciar DXSpider si solo actualiza las webs.
Consulte 4.5 para el ciclo de vida.
Antes de actualizar, compruebe ambos servicios y respalde configuración
y datos locales mediante su procedimiento habitual. Registre la revisión:
  git log -1 --oneline
Actualice según Guia_DXS_ES y la rama autorizada del nodo; este manual
no indica cambiar de rama ni forzar git pull sobre cambios locales.
Vuelva al menú y elija solo el componente actualizado o ambos si procede.
Revise puertos y conserve modo y esquema. Incluso si el plan muestra
NO CONFIG CHANGES, aplíquelo tras actualizar código para recargar los
servicios afectados. Si estaban intencionadamente parados, seguirán
parados. Compruebe estado y versiones. No reinicie DXSpider salvo que la
actualización afecte también al código que tiene cargado.
Limitación actual: con los drop-ins de proxy remoto (4.3.1), el gestor
rechaza el plan y la instalación. En ese despliegue, tras actualizar el
código, reinicie solo los servicios instalados afectados que estaban
activos, con systemctl try-restart (4.5); los detenidos siguen detenidos.

4.5. CICLO DE VIDA Y ACTUALIZACIONES DE SERVICIOS
------------------------------------------------
DXSpider, DXWeb y DXWeb Admin son tres servicios systemd independientes:
  dxspider.service
  dxweb.service
  dxweb-admin.service
Cada servicio puede arrancarse, pararse, habilitarse o deshabilitarse por
separado. Las funciones web que intercambian información con DXSpider
requieren que esté disponible.
Actualizar archivos no recarga los procesos en ejecución. Reinicie
solo los servicios instalados afectados que estaban activos, con
systemctl try-restart; los detenidos siguen detenidos. Indique solo
unidades instaladas:
  - Módulos Perl cargados por cluster.pl: dxspider.service.
  - Código DXWeb: dxweb.service.
  - Código DXWeb Admin: dxweb-admin.service.
  - Componentes compartidos: todos los servicios que los carguen.
Ejemplo de reinicio coordinado si se modifica DXSpider y ambas webs
(interrumpirá temporalmente conexiones DX y sesiones web):

  systemctl try-restart dxspider.service
  systemctl try-restart dxweb.service dxweb-admin.service
  systemctl status dxspider.service dxweb.service dxweb-admin.service --no-pager

Si solo cambia código web, no es necesario reiniciar DXSpider. Cuando
la actualización afecta a los tres, se recomienda reinicio coordinado.
Verifique nombres y dependencias reales de unidades. Reiniciar no
actualiza Git ni aplica cambios de configuración del instalador.

4.6. RECOPILACIÓN DE MÉTRICAS (DXWEB ADMIN)
------------------------------------------
La recopilación está deshabilitada por defecto. Para activar recopilación
y almacenamiento de nuevas métricas vaya a:
  Supervision -> System -> Metrics collection
Habilite la opción. Deshabilitarla no impide supervisión en vivo, vistas
administrativas ni acceso a datos históricos existentes.

4.7. CAMBIO DE CONFIGURACIÓN EXISTENTE Y MIGRACIÓN
-------------------------------------------------
No reinstale DXSpider para cambiar puerto, modo o TLS de las webs.
Antes de cambiar nada, compruebe y registre:

  systemctl cat dxweb.service
  systemctl cat dxweb-admin.service
  systemctl is-active dxweb.service dxweb-admin.service
  systemctl is-enabled dxweb.service dxweb-admin.service
  ss -lntp | grep -E ':(7380|7381|7480|7481|27754)\b'

Guarde unidades y drop-ins en respaldo privado; con Nginx, también su
configuración (4.3). No comparta salidas con secretos. Registre URL y
estado actual. Abra el menú, elija aplicación o ambas, submenú 2,
introduzca los nuevos valores y revise el plan. Aplique solo si coincide
con lo previsto. Registre la transacción y pruebe nuevas URL, acceso a
DXSpider y la otra aplicación si está instalada.
Cambio de puerto: actualice enlaces de usuarios, DNS si procede, firewall
y proxy externo si existe. Verifique que Admin mantiene su conexión con
DXWeb. Si hay un drop-in incompatible, resuélvalo con respaldo y revise
otra vez el plan; no lo borre sin comprobarlo.
Direct -> Nginx: Nginx pasa a ocupar puertos públicos y las aplicaciones
se trasladan a 7480/7481. Compruebe conflictos, TLS y configuraciones
ajenas antes de confirmar. Prevea interrupción del servicio.
Nginx -> Direct: el motor rechaza Direct si detecta un sitio habilitado
dxweb.conf o dxweb-installer.conf. No insista ni borre el sitio sin
comprobar dependencias. El SYSOP debe respaldar, planificar la retirada
del sitio correspondiente sin tocar sitios ajenos, validar con nginx -t
y aplicar controladamente la configuración Nginx. Solo después repita
el plan Direct y compruebe ambos servicios.
Si no se garantiza migración o recuperación, cancele. No se proporciona
migración universal automática de sitios Nginx personalizados. El rollback
no revierte firewall, DNS, certificados externos ni modificaciones
manuales anteriores a la transacción.

5. CLOUDFLARE TURNSTILE: OBTENCIÓN Y CONFIGURACIÓN DE CLAVES
-----------------------------------------------------------
Turnstile NO genera claves automáticamente. Si desea habilitar la
protección, obténgalas en Cloudflare; necesita acceso a su cuenta.

5.1. OBTENCIÓN DE LAS CLAVES
----------------------------
  1. Abra https://dash.cloudflare.com/ e inicie sesión o cree una cuenta.
  2. Abra Turnstile y cree un widget (Add widget).
  3. Seleccione el modo Managed.
  4. Registre los hostnames EXACTOS que emplearán los navegadores para
     acceder a DXWeb y DXWeb Admin. Si comparten hostname con distintos
     puertos, registre el hostname; el puerto no forma parte del nombre
     autorizado. Si son distintos, incluya ambos cuando se permita.
  5. Para pruebas con túnel SSH y http://localhost:17380 y :17381,
     compruebe que localhost está autorizado en Turnstile. 127.0.0.1
     no equivale al hostname localhost. Autorizar uno no autoriza el
     otro. Cloudflare recomienda no autorizar dominios locales en las
     claves de producción; use una configuración de laboratorio separada.
  6. Copie Site Key (pública, navegador) y Secret Key (privada, servidor).
  7. No incluya Secret Key en capturas, tickets, repositorios, registros,
     archivos públicos ni comandos que permanezcan en el historial.

5.2. GUARDADO Y ACTIVACIÓN DESDE EL MENÚ
----------------------------------------
Abra el menú principal, opción 4 (Cloudflare Turnstile):
  1. Setup instructions (instrucciones)
  2. Show configuration status (estado y acceso)
  3. Store / replace keys (guardar o sustituir claves)
  4. Enable Turnstile (habilitar)
  5. Disable Turnstile (deshabilitar)
  6. Back (volver)
  7. Repair configuration access (reparar acceso, conservar claves y estado)

Seleccione 3, confirme e introduzca Site Key y Secret Key. En una
terminal interactiva se oculta la entrada de Secret Key. Se guardan en
/etc/dxweb/turnstile.json. Una configuración nueva empieza DISABLED;
sustituir claves conserva el estado anterior. Seleccione 4 para habilitar,
5 para deshabilitar y 2 para comprobar estado y acceso. Para modificar
la configuración se requiere root.

El directorio pertenece a root y tiene modo 0750; el archivo pertenece
a root y tiene modo 0640, con un grupo común a los servicios web instalados.
Con sysop:spider el propietario y grupo son root:spider. Los servicios
pueden leer pero no modificar la configuración, salvo si se ejecutan
como root. Otros miembros del grupo elegido también pueden leer; limite
sus miembros a cuentas de confianza.
La herramienta detecta User y Group efectivos de systemd, incluidos
drop-ins, y comprueba acceso bajo las identidades Unix correspondientes.
Usuarios distintos pueden compartir grupo; si no existe grupo común,
la operación falla explícitamente. No relaje permisos: configure un
grupo común de confianza o la misma identidad. DynamicUser no está
soportado. Para archivos antiguos root:root 0600, seleccione la opción 7
tras actualizar ambas aplicaciones: migra permisos sin cambiar claves
ni estado. El instalador comprueba el acceso antes de arrancar servicios
si existe la configuración predeterminada y rechaza cambios incompatibles.
El menú gestiona la ruta compartida predeterminada. Si se ha modificado
DXWEB_TURNSTILE_CONFIG manualmente, configure y verifique esa ruta como
root mediante --path. Restricciones adicionales del sandbox systemd
requieren comprobar los servicios en ejecución.

Las aplicaciones comparten las claves. El menú no crea claves por
aplicación ni valida los hostnames de Cloudflare. Ambas leen configuración
bajo demanda: no es necesario reiniciar DXSpider al cambiar claves;
pruebe con una sesión de navegador nueva. Para actualizar el código del
lector, reinicie ambos servicios web instalados que estén activos (4.5).
Una configuración inaccesible, incorrecta o insegura bloquea peticiones
protegidas y el endpoint de configuración devuelve HTTP 503; solo una
configuración realmente ausente o deshabilitada explícitamente desactiva
CAPTCHA. La política existente de contingencia del registro público DXWeb
es independiente: solo un fallo de transporte o HTTP 5xx clasificado
permite una excepción limitada (un intento por IP cada 60 segundos).
Tokens inválidos, errores de configuración y respuestas ambiguas no
permiten esa excepción. El inicio de sesión no utiliza esa contingencia.

5.3. COMPROBACIÓN FUNCIONAL DE TURNSTILE
----------------------------------------
Abra ambas webs mediante su hostname autorizado. Compruebe que aparece
el widget y puede completarse. En DXWeb pruebe login, logout y nuevo
login en la misma sesión; abra otra sesión y compruebe nueva verificación.
Pruebe también el registro público. En DXWeb Admin compruebe CAPTCHA
antes del login y autorización administrativa habitual (privilegios
suficientes); CAPTCHA no concede privilegios.
Para diagnosticar, consulte /turnstile-config.json en ambos servidores:
debe mostrar enabled y site_key pública, NUNCA secret_key. Si no aparece
el widget, revise consola del navegador, carga del script Cloudflare,
hostname autorizado y errores de inicialización. Si la clave es incorrecta,
no eluda el control; revise configuración y registros. HTTP 200 o WS 101
por sí solos no demuestran que funcione la autenticación.

Error 110200 (Domain not authorized): compruebe primero el hostname
EXACTO en la barra de direcciones de ambas webs. En laboratorio se ha
observado que localhost funciona y 127.0.0.1 falla con la misma clave.
Use el hostname autorizado; no desactive Turnstile ni cambie claves,
proxies o código para corregir una URL incorrecta. El ID de rayo no
sustituye la comprobación del hostname. Referencia oficial:
  https://developers.cloudflare.com/turnstile/troubleshooting/client-side-errors/error-codes/

6. COMPROBACIONES Y PRUEBAS DE SEGURIDAD
----------------------------------------
En el menú elija 1/2/3 y Service status. Compruebe además:

  systemctl is-active dxweb.service dxweb-admin.service
  systemctl show dxweb.service -p ActiveState -p MainPID
  systemctl show dxweb-admin.service -p ActiveState -p MainPID
  ss -lntp | grep -E ':(7380|7381|7480|7481)\b'

En HTTP directo (puertos predeterminados; sustituya por los configurados):

  curl -f http://127.0.0.1:7380/software-version.json
  curl -f http://127.0.0.1:7381/admin-version.json

Con Nginx, compruebe nginx -t y las URL públicas. Pruebe login, registro,
WebSocket, spots, supervisión y permisos.

6.1. ESTADO, ARRANQUE, PARADA Y REINICIO INDIVIDUAL
--------------------------------------------------
Desde el menú: seleccione 1 (DXWeb), 2 (Admin) o 3 (ambas) y Service status.
Desde la terminal Linux:

  systemctl status dxweb.service
  systemctl status dxweb-admin.service

active (running) indica proceso activo; inactive (dead), parado;
failed, fallo. Unit not found significa que no existe o no se ha cargado
la unidad. Pulse q para salir del visor. Para obtener solo el estado
use systemctl is-active seguido del nombre de unidad. is-enabled informa
si está habilitado el arranque automático.

Arrancar DXWeb o Admin, respectivamente:
  systemctl start dxweb.service
  systemctl start dxweb-admin.service

Parar DXWeb o Admin, respectivamente:
  systemctl stop dxweb.service
  systemctl stop dxweb-admin.service

Reiniciar DXWeb o Admin, respectivamente:
  systemctl restart dxweb.service
  systemctl restart dxweb-admin.service

Ejecute SOLO la línea del servicio que quiera gestionar; no necesita
parar o reiniciar DXSpider. Parar o reiniciar una web puede interrumpir
las sesiones de sus usuarios.

Habilitar arranque automático:
  systemctl enable dxweb.service
  systemctl enable dxweb-admin.service

Deshabilitar arranque automático:
  systemctl disable dxweb.service
  systemctl disable dxweb-admin.service

Enable no equivale a start; disable no equivale a stop. Compruebe siempre
is-active e is-enabled tras cambiar el estado. No habilite una unidad
que no vaya a utilizar. Si el motor acaba de instalar una unidad nueva
correctamente, no es necesario arrancarla otra vez.

6.2. PRUEBAS DESDE EL NAVEGADOR
--------------------------------
HTTP directo con navegador en el propio servidor:
  DXWeb:       http://localhost:7380/
  DXWeb Admin: http://localhost:7381/
Con Turnstile habilitado, use localhost solo si está autorizado en el
widget de laboratorio. 127.0.0.1 no es un sustituto equivalente para
Turnstile. Desde otro equipo de la LAN, use el hostname autorizado que
resuelva a la IP real DEL SERVIDOR DXSpider, no la del equipo usuario.

Acceso mediante túnel SSH (ejemplo, desde el equipo del navegador):
  ssh -N -o ExitOnForwardFailure=yes -L 17380:127.0.0.1:7380 -L 17381:127.0.0.1:7381 usuario@servidor
  DXWeb:       http://localhost:17380/
  DXWeb Admin: http://localhost:17381/
El 127.0.0.1 de -L identifica el destino TCP visto desde el servidor SSH;
no determina el hostname que Turnstile recibe del navegador. Los puertos
locales son ilustrativos. No cambie el destino TCP para resolver 110200.
Si localhost no está autorizado, use un hostname autorizado apropiado
para ese entorno; no debilite las protecciones de producción.
Ejemplo con IP ilustrativa (sustituya por la real):
  http://192.168.1.100:7380/
  http://192.168.1.100:7381/
Si hay DNS, utilice el hostname que resuelve a esa IP. Con HTTPS utilice
el hostname certificado y el esquema https.
Nginx HTTP, ejemplo con un hostname para ambas aplicaciones:
  http://cluster.example.com:7380/
  http://cluster.example.com:7381/
Nginx HTTPS:
  https://cluster.example.com:7380/
  https://cluster.example.com:7381/
Los nombres example.com son ilustrativos, no servidores reales. Use
hostname y puertos públicos del menú. No omita puerto salvo si es el
estándar del esquema (80/443). Desde otro equipo, localhost se refiere
a ESE equipo, no al servidor. No use 7480/7481 desde Internet.

6.2.1. TERMINAL LINUX DE DXWEB ADMIN
------------------------------------
ATENCIÓN: con HTTP directo, la sesión de Admin, la contraseña SSH y todo
lo que se escribe en el terminal viajan SIN CIFRAR por la red. Fuera de un
entorno aislado, use el terminal solo con HTTPS (o a través de un túnel
SSH como el anterior).

El terminal exige una sesión SYSOP (priv 9) y abre SSH contra localhost
solo con contraseña. Puede elegirse cualquier cuenta Unix; el sshd local
decide si la admite (root según PermitRootLogin). Para restringirlo, en
dxweb-admin/config.pl:
  our @terminal_allowed_users = ('cuenta1', 'cuenta2');
  our @terminal_allowed_ports = (22);

Reparto: Admin autoriza el terminal y establece la conexión, el cliente
SSH pide la contraseña y el servidor SSH autentica. Admin no lee hashes ni
captura, interpreta o guarda contraseñas.

REQUISITO OBLIGATORIO: el sshd de destino debe exigir contraseña no vacía
y no admitir accesos sin credenciales (PasswordAuthentication yes,
PermitEmptyPasswords no). El cliente SSH no puede imponerlo. Compruébelo
antes de usar el terminal, sin que ningún instalador modifique sshd:
  sudo sshd -T -C user=CUENTA,host=localhost,addr=127.0.0.1 | grep -Ei \
    'passwordauthentication|permitemptypasswords|authenticationmethods'
Repítalo con addr=::1. Si no puede acreditarlo, no dé el terminal por
validado.

6.3. PRUEBAS CON CURL
----------------------
Ejecute primero en el servidor (HTTP directo, puertos habituales).
127.0.0.1 es válido para estas comprobaciones HTTP de transporte; curl
no ejecuta el widget JavaScript ni verifica el CAPTCHA en el navegador:

  curl --max-time 10 -sS -o /dev/null -w 'DXWeb: %{http_code}\n' http://127.0.0.1:7380/
  curl --max-time 10 -sS -o /dev/null -w 'Admin: %{http_code}\n' http://127.0.0.1:7381/

Son peticiones GET; -o /dev/null descarta HTML y -w muestra código HTTP.
--max-time limita la espera. Para inspeccionar cabeceras sin depender
de que la aplicación admita HEAD:
  curl --max-time 10 -sS -D - -o /dev/null http://127.0.0.1:7380/
Compruebe rutas JSON de versión:
  curl --max-time 10 -fsS http://127.0.0.1:7380/software-version.json
  curl --max-time 10 -fsS http://127.0.0.1:7381/admin-version.json

Las versiones conjuntas de DXWeb y Admin solo se muestran dentro de una
sesión de Admin.
Con Nginx, primero compruebe el backend desde el servidor:
  curl --max-time 10 -fsS http://127.0.0.1:7480/software-version.json
  curl --max-time 10 -fsS http://127.0.0.1:7481/admin-version.json
  nginx -t
Después pruebe la URL pública real. Ejemplo HTTP:
  curl --max-time 10 -fsS http://cluster.example.com:7380/software-version.json
  curl --max-time 10 -fsS http://cluster.example.com:7381/admin-version.json
Para HTTPS (directo o Nginx), cambie http por https y use el hostname
cubierto por el certificado. No use -k como solución a errores TLS.
Repita desde el equipo cliente para verificar acceso remoto. Sustituya
puertos públicos por los realmente configurados.

Interpretación general:
  200     Respuesta HTTP correcta; no prueba conectividad del clúster.
  301/302 Redirección: comprobar Location y destino esperado.
  401/403 Autenticación o acceso restringido: revisar permisos.
  404     Ruta inexistente o sitio incorrecto: comprobar URL.
  502/504 Nginx no obtiene respuesta válida/a tiempo del backend.
  000     curl no recibió respuesta HTTP: leer el error.
  Connection refused: comprobar listener, puerto y posibles rechazos.
  Timeout: comprobar rutas, firewall y respuesta del servicio.
  Error TLS: revisar hostname, fechas, certificado y confianza.

6.4. COMPROBACIÓN FUNCIONAL Y LISTA DE VERIFICACIÓN
--------------------------------------------------
Un proceso activo y HTTP 200 son condiciones útiles pero insuficientes.
  A. Compruebe DXSpider activo y listener accesible desde aplicaciones.
     No pruebe 27754 con un navegador HTTP.
  B. Abra DXWeb, compruebe carga y recepción de spots cuando haya tráfico.
     Pruebe login/logout con una cuenta válida.
  C. Abra Admin, autentíquese con privilegios administrativos y compruebe
     que la supervisión refleja datos del nodo.
  D. Si no hay tráfico, no confunda ausencia de spots con fallo;
     compruebe otras funciones en vivo y registros de conexión.
  E. En las herramientas de desarrollador del navegador compruebe red
     y errores WebSocket; HTTP 101 no demuestra autenticación.
  F. Si Turnstile está habilitado, haga las pruebas de 5.3.
  G. Revise estado, puertos, versiones y logs de ambos servicios.
  H. Compruebe desde el equipo que realmente utilizará la web.
No realice registros de prueba ni comandos que cambien datos reales
sin una cuenta de prueba y autorización del SYSOP.

7. RECUPERACIÓN DESDE EL MENÚ
-----------------------------
Las transacciones se guardan normalmente en:
  /var/backups/dxweb-installer/
En el menú principal elija 5 Rollback. Introduzca la ruta absoluta de la
transacción que contiene manifest.json. Primero se presenta el plan de
recuperación; después se pide confirmación para aplicarlo. No revierta
sin inspeccionar el plan.
Rollback restaura configuración y estado de servicios; NO cambia revisión
Git. Al revertir primera instalación pueden desaparecer las unidades
(LoadState=not-found, ActiveState=inactive). El motor crea checkpoint de
seguridad y usa parada acotada. No repita rollback a ciegas ni restaure
unidades manualmente sin revisar estado y registros. No borre bases de
datos, filtros, certificados ni configuración local para recuperar.
Localice transacciones disponibles:
  ls -lt /var/backups/dxweb-installer/
Cada directorio identifica una operación. Seleccione la correcta, no
necesariamente la más reciente. Examine manifest.json localmente; no
publique contenido privado. Tras recuperar, repita sección 6. Si una
actualización de código es incompatible, la recuperación Git es separada.
Turnstile se gestiona independientemente de las transacciones de unidades;
compruebe opción 2 y, si procede, opción 7 después de recuperar identidad.

8. REFERENCIA TÉCNICA: MODOS, PUERTOS Y CONFIGURACIÓN
----------------------------------------------------
8.1. MODOS Y PUERTOS
--------------------
  Modo                 DXWeb          Admin          DXSpider IntMsg
  Directo HTTP         0.0.0.0:7380   0.0.0.0:7381   127.0.0.1:27754
  Nginx, backend HTTP  127.0.0.1:7480 127.0.0.1:7481 127.0.0.1:27754
  Nginx, público       puerto 7380    puerto 7381    no publicado

En Direct, HTTPS configura TLS en las aplicaciones. En Nginx, HTTPS
configura TLS en el proxy y las aplicaciones mantienen HTTP en loopback.
27754 no es un puerto de navegador. Predeterminado: 127.0.0.1:27754.
Una actualización conserva DXS_HOST y DXS_PORT de las unidades existentes.
Las unidades nuevas de DXWeb Admin ya no reciben DXS_HOST, porque Admin se
conecta siempre a 127.0.0.1. Una unidad de Admin existente conserva su línea
DXS_HOST; si su valor no es 127.0.0.1, el plan avisa de que Admin lo ignora.

8.2. VARIABLES DE CONFIGURACIÓN Y PUERTOS
-----------------------------------------
Estas variables se establecen mediante Environment= en unidades systemd.
El motor genera las variables de escucha, incluida MOJO_REVERSE_PROXY,
según el modo; no necesita editarlas manualmente si utiliza el
instalador.
También gestiona DXWEB_TRUST_LOOPBACK_PROXY: una unidad nueva recibe 0 en
modo directo y 1 con Nginx local; al cambiar de modo se establece el valor
del nuevo modo y el plan lo indica; sin cambio de modo se conserva el valor
existente, incluida su ausencia (el valor por defecto de la aplicación es
1), y el plan avisa si difiere del recomendado.
Nunca genera DXWEB_TRUSTED_PROXIES: una lista existente se conserva siempre
y el plan avisa al cambiar de modo para que se revise.
Las demás líneas Environment= de una unidad instalada, sus otras directivas,
los comentarios y las líneas de [Install] se conservan tal cual. Las
variables gestionadas y las dos de confianza deben tener la forma simple
Environment=NOMBRE=valor, una por línea, y User= y Group= la forma
User=nombre; cualquier otro formato (comillas, varias variables en una
línea, escapes, un Environment= vacío) detiene el plan para que se
reconcilie, en lugar de reescribirse.

  Variable              Aplicación       Función
  --------------------  ---------------  -----------------------------
  DXS_HOST              DXWeb            Host listener IntMsg (Admin usa
                                         siempre 127.0.0.1; sus unidades
                                         nuevas lo omiten)
  DXS_PORT              Ambas            Puerto listener IntMsg
  HTTP_HOST             DXWeb            Dirección de escucha HTTP
  HTTP_PORT             DXWeb            Puerto de escucha HTTP
  DXWEB_HOST            DXWeb Admin      Dirección escucha Admin
  DXWEB_PORT            DXWeb Admin      Puerto escucha Admin
  DXWEB_CLIENT_PORT     DXWeb Admin      Puerto backend DXWeb
  DXWEB_CLIENT_HOST     DXWeb Admin      Host de conexión a DXWeb
  DXWEB_CLIENT_SCHEME   DXWeb Admin      Esquema conexión DXWeb
  DXWEB_SCHEME          Ambas            Esquema HTTP/HTTPS
  DXWEB_PUBLIC_HOST     Ambas            Hostname público, si se indica
  MOJO_REVERSE_PROXY    Ambas            Procesamiento proxy Mojolicious
  DXWEB_TRUSTED_PROXIES Ambas            Lista IP exactas de proxies remotos
  DXWEB_TRUST_LOOPBACK_PROXY Ambas        Confianza loopback (0/1)
  DXSPIDER_ROOT         Ambas            Ruta árbol DXSpider
  DXWEB_TLS_CERT        Ambas            Certificado TLS directo
  DXWEB_TLS_KEY         Ambas            Clave privada TLS directo

Valores habituales en instalación nueva:
  Variable              Directo HTTP      Con Nginx
  --------------------  ----------------  -----------------------------
  DXS_HOST              127.0.0.1         127.0.0.1
  DXS_PORT              27754             27754
  HTTP_HOST             0.0.0.0           127.0.0.1
  HTTP_PORT             7380              7480
  DXWEB_HOST            0.0.0.0           127.0.0.1
  DXWEB_PORT            7381              7481
  DXWEB_CLIENT_PORT     7380              7480
  MOJO_REVERSE_PROXY    0                 1

DXS_HOST y DXS_PORT identifican IntMsg de DXSpider, no el acceso HTTP del
navegador. Al actualizar, el motor conserva los valores existentes.
HTTP_HOST y HTTP_PORT son exclusivos de DXWeb. DXWEB_HOST y DXWEB_PORT
son de Admin. DXWEB_CLIENT_PORT indica a Admin el puerto backend de
DXWeb, no el puerto público del proxy. DXWEB_CLIENT_HOST y
DXWEB_CLIENT_SCHEME se generan según modo y esquema. Con Nginx local,
las webs escuchan HTTP en loopback aunque el acceso público use HTTPS.
El gestor establece MOJO_REVERSE_PROXY=0 para acceso directo y 1 para
Nginx local. La confianza de Origin y de IP del cliente se controla en
las aplicaciones mediante DXWEB_TRUST_LOOPBACK_PROXY (por defecto 1 por
compatibilidad) y DXWEB_TRUSTED_PROXIES (por defecto vacía).
Valores explícitos recomendados:

  Variable                    Directo  Nginx local  Nginx remoto
  DXWEB_TRUST_LOOPBACK_PROXY    0        1            0
  DXWEB_TRUSTED_PROXIES         vacía    vacía        192.0.2.10
  MOJO_REVERSE_PROXY            0        1            0

192.0.2.10 es una IP de ejemplo; sustituir por la dirección TCP origen
real de Nginx vista por el backend. Se admiten varias IP exactas IPv4/IPv6
separadas por comas, sin CIDR, DNS ni comodines. Las direcciones loopback
se gestionan con DXWEB_TRUST_LOOPBACK_PROXY. Reinicie cada aplicación
configurada tras cambiar su entorno. No confíe en cabeceras reenviadas
por clientes directos. Consulte 4.3.1.

Recomendación para acceso directo: las tres variables deben tener en cada
servicio los valores de «Directo» indicados arriba. El gestor escribe
MOJO_REVERSE_PROXY=0 y, en unidades nuevas, DXWEB_TRUST_LOOPBACK_PROXY=0.
Una instalación anterior conserva el valor por defecto de la aplicación (1)
hasta que cambie de modo; para fijarlo sin cambiar de modo, y para fijar
la lista, use "systemctl edit" en cada servicio instalado y reinícielo:
  [Service]
  Environment=DXWEB_TRUST_LOOPBACK_PROXY=0
  Environment=DXWEB_TRUSTED_PROXIES=
Limitación actual: el gestor rechaza un drop-in que contenga
MOJO_REVERSE_PROXY o ajustes de escucha; no los ponga en un drop-in en una
instalación administrada por el gestor.
La lista vacía no desactiva por sí sola la confianza en loopback. Antes de
cambiar de modo, revise estos valores: Nginx local requiere confianza en
loopback 1.
Conflictos de confianza: un drop-in o un EnvironmentFile= que fije
DXWEB_TRUST_LOOPBACK_PROXY a un valor distinto del que exige el nuevo modo
detiene el plan, indicando el fichero, cuando la unidad es nueva, cambia
el modo o se selecciona Nginx; lo mismo ocurre si sus ajustes de confianza
no pueden verificarse (EnvironmentFile= con comodines o comillas,
PassEnvironment= o UnsetEnvironment= que nombren la variable, un fichero
ilegible). Si nada de esto se da y el modo no cambia, el plan solo avisa.
El gestor nunca edita ni elimina un drop-in: reconcílielo usted y repita
el plan. Si existe el override local 90-dxweb-direct-no-proxy.conf,
retírelo o adáptelo antes de activar un proxy; si contiene
MOJO_REVERSE_PROXY, el gestor lo rechaza también en modo directo. Conserve
los demás overrides. Un drop-in con DXWEB_TRUSTED_PROXIES no es un
conflicto: la lista se conserva y se muestra en un aviso al cambiar de modo.

DXWEB_TLS_CERT y DXWEB_TLS_KEY solo se incluyen cuando las webs
sirven HTTPS directamente. Con Nginx, configure certificado y clave en
el proxy, no en backends HTTP.
Para comprobar los valores reales instalados:
  systemctl cat dxweb.service
  systemctl cat dxweb-admin.service
Los ejemplos describen instalación nueva; las unidades existentes pueden
conservar otros valores locales.

8.3. DIRECCIONES DE ESCUCHA Y DE ACCESO
--------------------------------------
0.0.0.0 significa escucha en todas las interfaces IPv4 del servidor.
No es la dirección IP que identifica a un servidor remoto. 127.0.0.1 es
loopback IPv4, accesible desde el mismo host. localhost suele resolver a
127.0.0.1 y/o ::1; si solo hay escucha IPv4 y localhost falla, pruebe
127.0.0.1. La IP de red del servidor identifica una interfaz concreta.
Para localizar direcciones disponibles:
  ip -4 addr show
En modo directo, el motor genera 0.0.0.0. Por ello 127.0.0.1 y localhost
suelen funcionar desde el servidor; desde otro equipo puede utilizarse
IP o DNS del servidor si la red lo permite. En algunos sistemas Linux
también funciona localmente http://0.0.0.0:7380/ o http://0.0.0.0:7381/;
no es una URL portable ni recomendada: use 127.0.0.1 o localhost.
En Nginx local, backends escuchan en 127.0.0.1 y navegador usa puerto público.
Ejemplo directo:
  LISTEN ... 0.0.0.0:7380
  LISTEN ... 0.0.0.0:7381
  LISTEN ... 127.0.0.1:27754
En pruebas anteriores, el SYSOP verificó MOJO_REVERSE_PROXY=0 y acceso
local con 127.0.0.1, localhost y 0.0.0.0. Esto no prueba acceso remoto.
DXWEB_CLIENT_HOST=127.0.0.1 indica a Admin dónde busca DXWeb; no restringe
el acceso del navegador a Admin. DXS_HOST=127.0.0.1 indica el destino
técnico DXSpider, tampoco la escucha web. Cambiar una variable no equivale
a cambiar las demás. MOJO_REVERSE_PROXY=1 no arranca Nginx ni cambia
puertos por sí mismo.

9. REGISTROS Y DIAGNÓSTICO
--------------------------
  journalctl -u dxweb.service -n 100 --no-pager
  journalctl -u dxweb-admin.service -n 100 --no-pager
  systemctl status dxweb.service --no-pager
  systemctl status dxweb-admin.service --no-pager
Con Nginx:
  nginx -t
  journalctl -u nginx.service -n 100 --no-pager
Si se detecta un sitio Nginx incompatible, no borre su configuración;
prepare migración con respaldo. Si aparece NO CONFIG CHANGES, aún puede
necesitar aplicar instalación desde el menú tras actualizar Git.
Para seguir mensajes en tiempo real en otra terminal:
  journalctl -u dxweb.service -f
  journalctl -u dxweb-admin.service -f
Ctrl+C termina el visor, no los servicios.
Orden recomendado de diagnóstico:
  1. Servicio fallido: journalctl, rutas, cuentas, permisos,
     dependencias Perl y certificados cuando proceda.
  2. Activo sin acceso local: ss, puerto, esquema HTTP/HTTPS y curl;
     revisar conflictos y drop-ins systemd.
  3. Acceso local correcto, remoto fallido: IP, DNS, firewall y rutas
     antes de reinstalar nada.
  4. Nginx devuelve 502/504: nginx -t, logs y curl a backends 7480/7481
     desde el propio servidor.
  5. Página carga sin datos: DXSpider, IntMsg y WebSocket; revisar logs.
     No confundir HTTP con la conexión del protocolo WebCluster.
  6. Login falla: credenciales, privilegios y Turnstile si habilitado.
     No desactive controles para ocultar el problema.
No cambie permisos masivamente, reinstale ni borre como primer paso.
Conserve los errores y diagnostique la causa.

10. EJEMPLOS TÉCNICOS DE SYSTEMD
--------------------------------
Se distribuyen cuatro ejemplos independientes:
  dxweb.service.example
  dxweb-admin.service.example
  dxweb.service.nginx.example
  dxweb-admin.service.nginx.example
Son referencias para pruebas manuales, NO pasos de instalación. El motor
crea directamente las unidades y conserva algunas opciones locales
previas. Una instalación real toma la identidad de los servicios
instalados, que puede no coincidir con los ejemplos (el dxspider.service
distribuido usa sysop:sysop).
Representan una instalación nueva con sysop:spider, /spider
como ruta física y DXS_HOST=127.0.0.1, DXS_PORT=27754. Si /spider es un
enlace simbólico, el motor usa la ruta física resuelta; ajuste esa ruta
antes de usar los ejemplos manualmente. Están incluidos en
/spider/dxweb/examples/. Compruebe sus valores frente al generador y
configuración local antes de utilizarlos manualmente. No sustituya una
unidad operativa por un ejemplo sin respaldo y revisión de diferencias.

11. LIMITACIONES Y SEGURIDAD
-----------------------------
Se recomienda HTTPS siempre que DXWeb o DXWeb Admin estén accesibles
por Internet o redes públicas. Es especialmente importante para Admin,
que proporciona funciones administrativas y exige autenticación. HTTP
sin cifrado debe reservarse para redes de confianza o pruebas controladas.
Nginx es un ejemplo de configuración, sin garantía de compatibilidad
universal. Nginx remoto puede configurarse explícitamente (4.3.1);
el despliegue real, las subrutas y los certificados requieren validación
separada. No cambie recursivamente propietario o permisos de /spider
para resolver problemas de acceso. La instalación no requiere detener
ni reinstalar DXSpider. No use este manual para gestionar otros proyectos.

11.1. FIREWALL, RED Y RESPONSABILIDADES DEL SYSOP
-------------------------------------------------
Firewall del host, routers, NAT, restricciones del proveedor y otras
políticas de red pueden impedir acceso aunque un servicio esté activo
y responda localmente. El SYSOP debe configurar y mantener esas reglas;
no se proporciona política universal. En modo directo, permita solo los
puertos públicos necesarios (normalmente TCP 7380/7381). En Nginx,
solo los puertos públicos del proxy que deban ser accesibles. No exponga
7480/7481 ni listener técnico 27754 a redes no confiables. Para Nginx
remoto permita los backends solo desde las IP de origen autorizadas
y el acceso local necesario (4.3.1). Restrinja
Admin a redes y usuarios autorizados. No abra todos los puertos ni
deshabilite firewall para probar. Escuchar en 0.0.0.0 no implica que todos
los equipos puedan conectar: depende de la red y sus reglas. Si curl
funciona en el servidor pero no en cliente, compruebe ruta de red y
reglas antes de cambiar la instalación. DNS, certificados, renovaciones,
permisos, exposición de servicios y variantes de configuración son
responsabilidad del SYSOP. No comparta claves privadas ni secretos Turnstile.


A. REFERENCIA TÉCNICA DEL MOTOR (NO ES EL PROCEDIMIENTO NORMAL)
--------------------------------------------------------------
Se conservan los ejemplos de argumentos de la edición anterior para
entender la operación interna y diagnosticar el motor. El procedimiento
normal del SYSOP sigue siendo el menú (secciones 3, 4 y 7). No ejecute
un comando --apply sin revisar antes el plan; los ejemplos de hostname,
certificados, identidades y transacciones deben adaptarse al nodo real.
--components dxweb o --components admin seleccionan una sola aplicación;
--components both selecciona ambas. La instalación no requiere copiar
manualmente archivos .service.

--perl RUTA (motor v0.58) fija el intérprete de Perl de los servicios. El
valor predeterminado es /usr/bin/perl, como en versiones anteriores. RUTA
debe ser una ruta absoluta a un fichero ejecutable y no puede contener
«..». Se usa en la línea ExecStart de las unidades de servicio y en las
comprobaciones del servicio (la de módulos del plan y el perl -c de apply),
de modo que lo que se comprueba es lo que se ejecutará. Una unidad ya
instalada se reescribe con el intérprete indicado (o el predeterminado) al
aplicar la instalación. Ejemplo, con Perl en una ubicación no estándar:

  perl dxweb/dxweb-manager.pl --action plan \
    --root /spider --components both --mode direct \
    --scheme http --user sysop --group spider --perl /usr/local/bin/perl

  perl dxweb/dxweb-manager.pl --action plan \
    --root /spider --components both --mode direct \
    --scheme http --user sysop --group spider

  perl dxweb/dxweb-manager.pl --action install \
    --root /spider --components both --mode direct \
    --scheme http --user sysop --group spider --apply

  perl dxweb/dxweb-manager.pl --action plan \
    --root /spider --components both --mode nginx \
    --scheme http --hostname web.example.net \
    --user sysop --group spider

  perl dxweb/dxweb-manager.pl --action install \
    --root /spider --components both --mode nginx \
    --scheme http --hostname web.example.net \
    --user sysop --group spider --apply

  perl dxweb/dxweb-manager.pl --action plan \
    --root /spider --components both --mode nginx \
    --scheme https --hostname web.example.net \
    --cert /etc/ssl/dxweb/fullchain.pem \
    --key /etc/ssl/dxweb/privkey.pem \
    --user sysop --group spider

  perl dxweb/dxweb-manager.pl --action install \
    --root /spider --components both --mode nginx \
    --scheme https --hostname web.example.net \
    --cert /etc/ssl/dxweb/fullchain.pem \
    --key /etc/ssl/dxweb/privkey.pem \
    --user sysop --group spider --apply

  perl dxweb/dxweb-manager.pl --action rollback \
    --backup /var/backups/dxweb-installer/TRANSACCION

  perl dxweb/dxweb-manager.pl --action rollback \
    --backup /var/backups/dxweb-installer/TRANSACCION --apply
