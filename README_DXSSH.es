DXSpider — Transporte SSH: instalación, configuración y uso
==============================================================================
24 Dec 2026 — ea3cv — experimental

SSH es opcional. Los usuarios y enlaces Telnet existentes siguen
funcionando sin cambios; ambos transportes pueden habilitarse en puertos
TCP distintos. Esta funcionalidad es experimental. Utilizar inicialmente
en nodos de pruebas y comunicar incidencias. La revision independiente y
las pruebas prolongadas sobre enlaces reales de red siguen pendientes.

Requisitos: Linux, el usuario habitual de DXSpider sin privilegios root,
Mojolicious, libssh >= 0.10.6 (libssh.so.4) y FFI::Platypus >= 2.00.
No necesita un servidor OpenSSH ni un servicio systemd independiente.
No cambiar el usuario, grupo ni propietarios de la instalacion existente.

Diagrama (red con nodos y usuarios SSH y Telnet, build 971 o posterior):
docs/dxssh/DXSpider_SSH_Telnet_ES.png

Permisos de directorios. DXSSH guarda sus claves de servidor y sockets en
local_data/ssh (modo 0700, usuario del servicio) y comprueba todos los
directorios superiores. Solo root y el usuario del servicio pueden ser sus
propietarios y ninguno puede ser escribible por otros usuarios. El usuario
y el grupo con que se ejecuta DXSpider son eleccion del administrador. Un
directorio del usuario del servicio puede tener escritura de grupo sea
cual sea su grupo: no hace falta que sea un grupo del servicio. Un
directorio de root con escritura de grupo se rechaza, salvo la raiz de
DXSpider y local_data cuando su grupo es un grupo del servicio. Quien
pueda escribir en un directorio por encima de local_data puede sustituir
lo que hay debajo, de modo que conceda escritura de grupo solo a grupos
de confianza. Si se rechaza un directorio, el registro muestra su ruta,
propietario, grupo y modo. DXSSH nunca cambia permisos; corregirlo
manualmente, por ejemplo: chmod g-w DIRECTORIO

Instalacion de dependencias SSH (elegir un metodo)

A. Paquetes Debian/Ubuntu (recomendado con el Perl del sistema):

   sudo apt update
   sudo apt install libssh-4 libffi-platypus-perl libmojolicious-perl

Mojolicious ya es una dependencia de DXSpider. Si esta instalado y
funciona con el Perl del nodo, no reinstalarlo ni sustituirlo solo por
habilitar SSH. Comprobar versiones con apt-cache policy. Distribuciones
antiguas pueden ofrecer versiones inferiores a las minimas requeridas.

B. Alternativa CPAN para los modulos Perl (incluido Perl propio/perlbrew):

   sudo apt install libssh-4 build-essential pkg-config libffi-dev cpanminus
   sudo cpanm FFI::Platypus
   # sudo cpanm Mojolicious   # solo si falta o requiere actualizacion

Para el Perl del sistema usar sudo cpanm como arriba. Con perlbrew u otro
Perl gestionado por el usuario, ejecutar cpanm sin sudo dentro de ese
entorno Perl. Instalar Mojolicious desde CPAN solo si falta o requiere
actualizacion. FFI::Platypus instala automaticamente sus dependencias
CPAN; Buffer y Memory pertenecen a la misma distribucion. libssh-4
sigue siendo una biblioteca del sistema: CPAN no la sustituye.
libssh-dev no es necesario para ejecutar DXSSH. Si la distribucion
ofrece libssh anterior a 0.10.6, utilizar una distribucion/paquete
compatible; no desactivar la comprobacion de version.

Herramientas cliente opcionales para pruebas y comprobacion de huellas:

   sudo apt install openssh-client

No instalar openssh-server para DXSSH. Ninguno de estos metodos es
necesario para un nodo exclusivamente Telnet que ya funcione correctamente.

Comprobar dependencias con el mismo interprete y entorno Perl con el
que se ejecuta el nodo:

   cd /spider
   perl perl/DXSSH/gateway.pl --check

Si falla, dejar SSH deshabilitado. Los nombres/versiones de los paquetes
pueden variar segun la distribucion. Comprobar biblioteca e interprete
reales. Revisar el limite de descriptores del servicio segun conexiones
simultaneas previstas: SSH utiliza descriptores adicionales. DXSSH no
configura un limite nuevo de sesiones establecidas. El agotamiento de
descriptores y las salidas extremadamente grandes siguen en evaluacion.

Como usuario de DXSpider, respaldar la configuracion existente y editar
/spider/local/Listeners.pm. Conservar todas las entradas de escucha
existentes, incluido el puerto Telnet. Anadir una entrada SSH.
Ejemplo para IPv4:

   @listen = (
       ["0.0.0.0", 7300],          # Telnet IPv4
       ["0.0.0.0", 7322, "SSH"],   # SSH IPv4
   );

Alternativamente, para IPv6 e IPv4 en sistemas con escucha dual:

   @listen = (
       ["::", 7300],               # Telnet IPv4 e IPv6
       ["::", 7322, "SSH"],        # SSH IPv4 e IPv6
   );

Usar el puerto Telnet real (7300 es solo un ejemplo). No habilitar ambas
familias comodin en el mismo puerto si crean conflictos. Para restringir
la prueba al propio host, usar 127.0.0.1 o ::1 en la entrada SSH.
7322 es un ejemplo: puede elegirse otro puerto. Revisar el cortafuegos.
No exponer la escucha experimental a redes no confiables.

Comprobar sintaxis y reiniciar DXSpider mediante su metodo habitual:

   perl -c /spider/local/Listeners.pm
   sudo systemctl restart dxspider    # solo si esta es su unidad de servicio
   ss -ltn | grep -E ':7300|:7322'

Si el arranque es manual, detener el nodo normalmente y volver a
arrancarlo con su usuario habitual no root (desde /spider/perl,
./cluster.pl). No arrancar una segunda instancia. Es necesario reiniciar
para activar o eliminar escuchas. DXSpider arranca y detiene el gateway
SSH automaticamente. En el primer arranque correcto crea
/spider/local_data/ssh, el par persistente de claves ED25519 de identidad
del servidor y known_hosts. No crea usuarios de Linux. Mantener el
directorio privado y no compartir nunca la clave privada.

Para probar un acceso de usuario, usar el indicativo y la contrasena
existentes en DXSpider:

   ssh -p 7322 INDICATIVO@HOST
   ssh -T -p 7322 INDICATIVO@HOST    # sin solicitar terminal

Comprobar la huella del servidor antes de aceptar su identidad.
El sysop puede obtenerla en el servidor mediante:

   ssh-keygen -lf /spider/local_data/ssh/ssh_host_ed25519_key.pub

SSH exige contrasena DXSpider; las claves publicas SSH identifican al
servidor, no permiten autenticar usuarios sin contrasena. No proporciona
shell del sistema operativo, exec, SFTP ni reenvio de puertos. Los
comandos habituales del cluster, incluido bye, quit y exit, funcionan
como siempre. Telnet sigue disponible.

Una sesion SSH funciona siempre con exactamente el indicativo con el que
se autentico. Nunca recibe un SSID libre (CALL-1, CALL-2...) por
allowmultiple, aunque este activado; Telnet conserva su comportamiento
historico. Si ese indicativo ya tiene una sesion, bumpexisting decide como
en cualquier otro transporte: la nueva sesion SSH sustituye a la anterior,
o se rechaza y se conserva la existente. Solo se usa otro SSID si el
usuario se autentica con ese SSID.

Para un enlace saliente por SSH, ambos extremos deben soportar el
protocolo de nodo correspondiente y el remoto debe ofrecer SSH.
Configurar el registro y contrasena DXUser del nodo remoto como siempre.
Habilitar una escucha SSH en el nodo local como se indica arriba,
tambien para enlaces SSH salientes. La primera conexion a un host
desconocido guarda automaticamente su clave publica en
/spider/local_data/ssh/known_hosts (confianza en el primer uso, TOFU).
Equivale a responder afirmativamente al primer aviso de clave SSH.
La clave debe quedar guardada y verificada antes de enviar la contrasena
DXUser. Las conexiones posteriores deben coincidir con la clave guardada;
una clave cambiada, otro tipo de clave inesperado o un error del almacen
de confianza rechazan la conexion. Para reforzar la primera conexion,
obtener la clave publica remota por un canal independiente y comprobar
su huella antes de anadirla con el host y puerto reales, por ejemplo:

   [remote.example.net]:7322 ssh-ed25519 BLOB_DE_CLAVE_PUBLICA_VERIFICADA

Sustituir por los datos de la clave publica real, no este marcador.
TOFU por si solo no protege la primera conexion de una suplantacion
activa. Nunca copiar la clave privada remota. Usar el mismo host en el
script. Ante un cambio legitimo de clave, verificar la nueva huella por
un canal independiente antes de sustituir la entrada de ese host.
Detener DXSpider antes de editar known_hosts y conservar las demas
entradas. Los nombres de host se resuelven fuera del bucle del gateway
(Net::DNS::Native si esta instalado, o un subproceso de Mojolicious limitado a
10 segundos). Si ninguno esta disponible, la conexion se rechaza en lugar de
bloquear el gateway; usar una IP literal. Se admiten direcciones IPv6 de enlace
local con zona (fe80::1%eth0).

Dimensionamiento de recursos. El gateway mantiene unos tres descriptores de
fichero por sesion SSH establecida (el socket TCP, un duplicado de libssh y el
flujo IPC hacia el nodo), mas algunos por cada negociacion pendiente. Como
estimacion prudente, el limite blando habitual de 1024 permite unas 300 sesiones
SSH simultaneas. Antes de atender a muchos usuarios SSH, subirlo para la cuenta
que ejecuta DXSpider, por ejemplo 'ulimit -n 8192' en el script de arranque o
LimitNOFILE=8192 en una unidad systemd. DXSpider no modifica este limite ni anade
limites de usuarios o nodos. Si un proceso agota los descriptores, las conexiones
nuevas esperan en la cola del kernel y el bucle de eventos puede consumir hasta un
nucleo completo de CPU hasta que se liberen; las sesiones establecidas siguen
funcionando. Lo mismo ocurre con las escuchas Telnet.

Cola de salida. Si se encolan mas de 256 KiB para una sesion SSH en una sola
rafaga (por ejemplo el comando type sobre un fichero muy grande con set/page 0),
la sesion se desconecta para proteger la memoria y el log de depuracion registra
'output queue limit exceeded'. Telnet no tiene este tope.

En /spider/connect/<nodo-remoto>, con la convencion habitual de nombres:

   timeout 30
   connect ssh remote.example.net 7322
   'login:' 'INDICATIVO-NODO-LOCAL'
   'password:' 'CONTRASENA-DXUSER-DEL-REMOTO'
   client INDICATIVO-NODO-REMOTO ssh

Sustituir los marcadores por los indicativos, host y contrasena DXUser
del remoto. El login identifica al nodo LOCAL ante el nodo REMOTO.
Mantener privado el script. No copiar credenciales reales a logs ni
documentacion. El remoto debe tener el tipo de nodo DXUser apropiado.
Se admiten tambien los prompts abreviados 'ogin:' y 'assword:'.
Usar CONNECT y comprobar el enlace con LINKS, SHOW/CONNECT o STAT/CHANNEL.
SHOW/CONNECT incluye el puerto TCP real del remoto SSH y STAT/USER muestra
SSH en conexiones SSH activas. Debug registra motivos de fallo predefinidos
y la primera aceptacion de clave, no contrasenas. STAT/CHANNEL resume los
objetos internos de conexion y usuario sin volcar secretos ni reactores;
STAT/USER muestra el campo Password solo con privilegio 9 (nunca en AX.25):
No si no hay, la contrasena guardada en otro caso (texto plano; leerla por
SSH, no por Telnet).
Los scripts Telnet existentes siguen siendo validos.

Si es necesario, desconectar el enlace SSH, recuperar su script Telnet
anterior, comentar solo la entrada SSH de local/Listeners.pm y reiniciar
DXSpider. Los puertos Telnet quedan intactos. Conservar las claves para
uso futuro. Revisar mensajes DXSSH en debug y transport=ssh o
transport=telnet en el log de conexiones. Un fallo de dependencia o
escucha SSH deberia dejar Telnet disponible; comunicar cualquier
comportamiento inesperado.
