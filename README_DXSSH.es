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

Guías de usuario (PDF, revisión 1.7, build 978; Linux y macOS 6 páginas,
Windows 8; la primera página explica «Cómo funciona SSH»; acceso con contraseña
o clave pública con el cliente OpenSSH, y PuTTY en Windows; incluyen cómo
reutilizar una misma pareja de claves en varios nodos), una por sistema e idioma:
  docs/dxssh/SSH_User_Guide_Windows.es.pdf   docs/dxssh/SSH_User_Guide_Windows.en.pdf
  docs/dxssh/SSH_User_Guide_macOS.es.pdf     docs/dxssh/SSH_User_Guide_macOS.en.pdf
  docs/dxssh/SSH_User_Guide_Linux.es.pdf     docs/dxssh/SSH_User_Guide_Linux.en.pdf
Están dirigidas al usuario final; el registro de una clave y la parte del
sysop se describen más abajo en este fichero. El procedimiento con PuTTY no
se ha probado con un cliente PuTTY real.

Guía de enlaces entre nodos (PDF, revisión 1.7, 14 páginas; para sysops):
  docs/dxssh/SSH_Node_Link_Guide.es.pdf      docs/dxssh/SSH_Node_Link_Guide.en.pdf
Empieza por «Cómo funciona SSH» (servidor, cliente y admisión DXSpider, con las
cuatro parejas de los dos nodos). Paso a paso de un enlace SSH con contraseña o
con clave pública, con ejemplos en ambos sentidos, intercambio de claves,
negociación automática, primer arranque, dónde se guardan los datos SSH y
known_hosts. Los ejemplos usan indicativos y dominios ficticios; no son sesiones reales.

Otras guías (texto, build 978), en español e inglés (.es.txt / .en.txt):
  docs/dxssh/SSH_Sysop_Guide.es.txt        el sysop: qué conserva el nodo (clave
                                           de servidor, known_hosts, par del
                                           nodo, claves de usuario), cómo
                                           comprobarlo, mensajes del log,
                                           create_sysop y update_sysop
  docs/dxssh/SSH_Recovery_Guide.es.txt     reinstalación, traslado a otra
                                           máquina, copia, restauración y
                                           verificación
  docs/dxssh/SSH_Integration_Spec.es.txt   para autores de programas de log,
                                           concurso y terminal (Windows, macOS,
                                           Linux)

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
Desde la build 978 el par de claves del servidor y known_hosts se guardan
también en el registro DXUser del indicativo propio del nodo (campos
ssh_host_pubkey, ssh_host_privkey, ssh_known_hosts), de modo que una copia de
la base, una restauración o un traslado a otra máquina conservan la misma
identidad SSH. Los ficheros siguen siendo la copia operativa; una clave
existente nunca se sustituye por la otra copia (véase SSH_Sysop_Guide.es.txt).

Cómo funciona la autenticación SSH. SSH comprueba dos identidades distintas, en
este orden, tanto con contraseña como con clave pública:
  1. El cliente autentica al servidor. El servidor presenta su clave pública de
     servidor y demuestra con una firma que posee la privada; el cliente la
     comprueba con known_hosts o su mecanismo de confianza equivalente. En un
     enlace saliente de DXSSH sin entrada anterior, TOFU aprende la clave:
     verificar la huella por un canal independiente antes de confiar en ella.
     Una clave cambiada no debe aceptarse sin comprobarla.
  2. El servidor autentica al cliente, por uno de dos métodos: la contraseña
     DXSpider (set/password) o una clave pública con la firma de su privada
     (pública autorizada con set/sshkey para el indicativo exacto).
  3. DXSpider aplica sus controles nativos de admisión, como en Telnet; una
     credencial válida no garantiza la admisión si falla otro control.
                        Contraseña             Clave pública
  Servidor (fase 1)     clave de servidor      clave de servidor
  Cliente  (fase 2)     contraseña DXSpider    clave del cliente
La fase 1 es común a ambos métodos: la pareja de servidor ya existía cuando
DXSSH solo admitía contraseña; la autenticación por clave añadió la pareja
propia del nodo para actuar como cliente. No son dos públicas de una misma
pareja: cada una tiene su propia privada. Dos nodos con DXSSH tienen dos parejas
por nodo, cuatro en total:
  Clave pública   EA4URE-90                     EA2CW-4
  Servidor        su ssh_host_ed25519_key.pub   su ssh_host_ed25519_key.pub
  Cliente         su show/sshnodekey            su show/sshnodekey
Ejemplo: EA4URE-90 inicia el enlace hacia EA2CW-4 (el sentido es el de inicio,
no una restricción del flujo de spots):
  EA4URE-90 (cliente)                          EA2CW-4 (servidor)
            <------  1. pública de servidor de EA2CW-4 + firma
  verifica su identidad
            ------>  2. contraseña de EA4URE-90, o su pública + firma
                        comprueba la credencial del registro de EA4URE-90
                     3. admisión DXSpider
Las públicas de servidor se presentan solas en la negociación: los sysops se
facilitan la huella (o la pública verificada) para comprobarla con la confianza
del cliente; la host key del vecino NO se registra con set/sshkey. Con auth key,
el sysop que inicia el enlace consulta show/sshnodekey y envía esa pública y su
huella al receptor, que ejecuta set/sshkey con el indicativo completo del
origen. Si se invierte el sentido, se autoriza la pública del otro nodo en el
nuevo receptor; no hacen falta dos conexiones simultáneas. Se reutiliza la
misma pareja propia con todos los vecinos y nunca se envía la privada. Un
usuario final genera su pareja de autenticación una sola vez en su ordenador y
no necesita pareja de servidor local; con contraseña no necesita pareja de
cliente. Que el cliente confíe en el servidor NO significa que el servidor haya
autorizado al cliente.

Primer arranque e identidades. No hay que ejecutar ssh-keygen ni set/sshnodekey
para preparar un nodo: al arrancar con una escucha SSH, DXSpider genera por sí
mismo, si no existen, DOS parejas Ed25519 distintas:
  * Identidad de servidor (ssh_host_ed25519_key y su .pub en local_data/ssh):
    la comprueban los usuarios y nodos que se conectan a este nodo.
  * Identidad de autenticación del nodo (ssh_node_pubkey / ssh_node_privkey, en
    el registro del indicativo propio): la que este nodo usa al iniciar un
    enlace con "auth key". No es un fichero de local_data/ssh.
Las parejas válidas existentes se reutilizan; una pareja incompleta o
inconsistente no se sustituye automáticamente. Actualizar o reiniciar no genera
claves nuevas ni reconstruye la base de usuarios (solo se añaden campos al
registro existente). Son claves distintas: una identifica el servidor ante el
cliente y la otra autentica al nodo que inicia el enlace; ninguna autoriza a
usuarios por sí misma.

Para probar un acceso de usuario, usar el indicativo y la contrasena
existentes en DXSpider:

   ssh -p 7322 INDICATIVO@HOST
   ssh -T -p 7322 INDICATIVO@HOST    # sin solicitar terminal

Comprobar la huella del servidor antes de aceptar su identidad.
El sysop puede obtenerla en el servidor mediante:

   ssh-keygen -lf /spider/local_data/ssh/ssh_host_ed25519_key.pub

SSH acepta la contrasena DXSpider o, si el usuario la ha registrado, la
clave publica SSH de ese indicativo exacto (ver "Autenticacion por clave
publica" al final de este fichero). La clave del propio servidor lo
identifica ante los clientes. No proporciona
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

Para autenticarse con el par de claves propio de este nodo en lugar de
contrasena, sustituir la linea 'password:' por "auth key" (ver
"Autenticacion por clave publica"):

   timeout 30
   connect ssh remote.example.net 7322
   'login:' 'INDICATIVO-NODO-LOCAL'
   auth key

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


AUTENTICACION POR CLAVE PUBLICA
==============================================================================
Ademas de la contrasena DXSpider, SSH acepta autenticacion por clave publica
para usuarios y enlaces entre nodos. Telnet y AX.25 no cambian: siguen usando
la contrasena como siempre. Nada cambia para una cuenta sin clave.

Funcionamiento
  * Cada indicativo (cadena exacta: EA3CV y EA3CV-2 son cuentas distintas y
    nunca comparten ni heredan la clave) puede registrar UNA clave publica SSH,
    guardada en su registro DXUser (la base de usuarios existente; sin
    ficheros ni tablas nuevos).
  * Una entrada SSH con clave se comprueba contra la clave registrada y pasa
    por la misma admision que una entrada con contrasena: lockout,
    bumpexisting, privilegios, TML y tipo de nodo/usuario. La clave es una
    credencial, no una exencion.
  * Los metodos son independientes. Un cliente que ofrece una clave
    incorrecta es rechazado; DXSpider nunca retrocede a la contrasena por
    el (el cliente puede probarla despues si esta configurado para ello).
    Se aplica el mismo limite de tres intentos de autenticacion por conexion.
  * Quien ha entrado con clave se considera con credencial verificada: las
    ordenes que la exigen (set/sshkey, set/password...) estan disponibles,
    igual que tras entrar con contrasena.
  * Claves aceptadas: ssh-ed25519, ecdsa-sha2-nistp256/384/521 y ssh-rsa de
    3072 bits o mas. Una linea "TIPO BASE64 [comentario]" sin opciones. El
    comentario no se guarda.

Ordenes
  set/sshkey [INDICATIVO] CLAVE   registra (o sustituye) la clave publica
  unset/sshkey [INDICATIVO]       la elimina
  show/sshkey [INDICATIVO]        muestra tipo y huella (SHA256:...), no la clave
  set/sshnodekey                  crea el par propio del nodo (sysop, priv 9)
  set/sshnodekey replace          lo sustituye de forma expresa
  show/sshnodekey                 muestra la clave publica y huella del nodo
  stat/user INDICATIVO            solo priv 9: linea "SSH Public Key:" bajo Password
Cada usuario gestiona su clave; un sysop (priv 9, entrada verificada, nunca
desde un guion, orden remota o AX.25) puede gestionar la de otro indicativo
exacto. Una cuenta sin contrasena ni clave no puede registrar por si misma su
primera clave: la registra el sysop. La misma clave puede registrarse en
varios indicativos. Nunca se muestra ni se registra nada de una clave privada.

Para el sysop
  1. Nada que instalar: un nodo con DXSSH habilitado crea su propio par ED25519
     en el primer arranque si no lo tiene (nunca sustituye uno existente; un
     par inconsistente se avisa y se deja). show/sshnodekey (privilegio 9,
     entrada verificada) muestra la parte publica y su huella; set/sshnodekey
     replace crea un par nuevo de inmediato: los nodos que confiaban en el
     anterior deben recibir la clave publica nueva.
  2. Entregar la clave publica del nodo COMPLETA (tipo y Base64) y su huella al
     sysop remoto, que la registra para el indicativo de este nodo, SSID
     incluido; en el nodo remoto, como sysop:
        set/sshkey INDICATIVO-NODO-LOCAL ssh-ed25519 AAAA...
        show/sshkey INDICATIVO-NODO-LOCAL     (cotejar la huella)
     (el registro DXUser del nodo LOCAL debe existir en el remoto). Es la MISMA
     clave para todos los vecinos: no se genera una por enlace. Un enlace
     establecido transporta datos en ambos sentidos; si tambien debe poder
     iniciarlo el otro nodo, repetir el intercambio en sentido inverso (guia de
     enlaces).
  3. En el script de conexion usar "auth key" en lugar de la linea de
     contrasena (ver arriba). "auth password" es sinonimo del par habitual.
     Un script usa un metodo u otro; no hay retroceso entre ellos.
  4. Copias de seguridad: la exportacion de usuarios sin argumento (el
     user_json que se usa para restaurar) conserva las claves de usuario, el
     par de claves del nodo Y, desde la build 978, el par de claves del
     servidor y known_hosts, de modo que una restauracion devuelve la misma
     identidad y los vecinos y clientes no deben cambiar nada. Una exportacion
     a un fichero con nombre nunca contiene las claves SSH del nodo ni
     known_hosts. Tratar la copia como secreta, como ya ocurre con las
     contrasenas. Véase docs/dxssh/SSH_Recovery_Guide.es.txt.
  5. Las claves del servidor (identidad de este nodo ante los clientes) son
     distintas del par de autenticacion del nodo; no mezclarlas. Ambos pares
     se guardan en el registro del indicativo propio del nodo. La huella de
     servidor se ve en el sistema operativo (ssh-keygen -lf sobre el .pub de
     local_data/ssh); la de autenticacion, con show/sshnodekey. Nunca se envia
     una clave privada.
  6. known_hosts guarda la identidad de los servidores remotos a los que se
     conecta este nodo; no autoriza usuarios ni nodos y no sustituye a
     set/sshkey. Si se pierde, la copia del registro lo reconstruye al
     arrancar; sin ninguna copia, la clave se vuelve a aprender por TOFU en la
     primera conexion (no se pierden autorizaciones, pero si la confianza
     fijada: verificar las huellas por un canal independiente). Detalle en
     SSH_Sysop_Guide.es.txt, seccion 2.
  La clave privada se guarda en el mismo registro DXUser del indicativo del
  propio nodo y solo se usa para autenticar enlaces salientes; nunca se muestra.

Para usuarios: registrar una clave
  La pareja se genera una sola vez en el ordenador del usuario, no en
  DXSpider, y la misma clave publica puede registrarse en todos los nodos SSH
  compatibles (cada sysop la autoriza para el indicativo exacto, SSID
  incluido). Si se pierde la privada sin copia valida, hay que crear una
  pareja nueva y volver a autorizarla en todos los destinos.
  Linux y macOS (OpenSSH):
     ssh-keygen -t ed25519
     cat ~/.ssh/id_ed25519.pub        # copiar esta unica linea
     ssh -p 7322 INDICATIVO@HOST      # entrar con la contrasena y despues:
     set/sshkey ssh-ed25519 AAAA... usted@equipo
     (la proxima vez: ssh -p 7322 INDICATIVO@HOST usa la clave)
  Para que solo se pruebe la clave:
     ssh -o PreferredAuthentications=publickey -i ~/.ssh/id_ed25519 -p 7322 INDICATIVO@HOST
  Si hay muchas claves en un agente, usar -o IdentitiesOnly=yes -i FICHERO
  para ofrecer solo la deseada (las claves meramente ofrecidas y no
  registradas para el indicativo no cuentan como intento de entrada).
  Windows:
     * Windows 10/11 incluyen OpenSSH: ssh-keygen y ssh funcionan como arriba
       en PowerShell (claves en %USERPROFILE%\.ssh).
     * PuTTY: ejecutar PuTTYgen, generar una clave Ed25519 (o ECDSA), copiar el
       texto bajo "Public key for pasting into OpenSSH authorized_keys file"
       (es la linea que se da a set/sshkey), guardar la clave privada (.ppk) y
       seleccionarla en PuTTY en Connection > SSH > Auth > Credentials;
       Pageant puede custodiarla. Indicar el indicativo en
       Connection > Data > Auto-login username.
  Programas de terminal y de log: conectar con ssh -T (sin terminal) o con
  terminal, como se prefiera; ambos funcionan con claves. Proteger la clave
  privada con frase de paso.

Para desarrolladores de aplicaciones de radio, log y cluster
  * Usar una biblioteca SSH normal (libssh, libssh2, Paramiko, asyncssh, JSch...)
    y el indicativo como nombre de usuario; no existe protocolo propio.
  * Autenticar con "publickey" usando la clave registrada para ese indicativo
    exacto. No ofrecer varias claves en bucle: cada firma incorrecta cuenta
    como intento (3 por conexion). No reintentar en bucle.
  * Ofrecer una clave que solo se posee (la fase de consulta del protocolo)
    no es un intento de entrada; solo cuenta la peticion firmada.
  * La sesion es de texto, como la de contrasena; solicitar PTY solo si el
    programa lo necesita (basta el estilo ssh -T).
  * Guardar las claves privadas en el almacen de secretos del sistema.

Compatibilidad y libssh
  El gateway usa libssh mediante FFI (libssh-4). Se usan: ssh_message_auth_pubkey,
  ssh_message_auth_publickey_state, ssh_message_auth_reply_pk_ok_simple,
  ssh_userauth_publickey y las funciones ssh_pki_*. La autenticacion por clave
  se ha probado con clientes OpenSSH reales y dos nodos reales con libssh
  0.11.5 (Debian 13) y con libssh 0.10.6 (paquete libssh-4 0.10.6-0+deb12u2 de
  Debian 12, no instalado en el sistema: desempaquetado y cargado con
  LD_LIBRARY_PATH en un laboratorio aislado). No se han probado otras versiones.
  Claves RSA: ssh-rsa de 3072 bits o mas se acepta para autenticar, pero una
  linea de clave de 3072 bits (unos 570 caracteres) supera el limite nativo de
  linea de ordenes de DXSpider (512 caracteres, maxcmdlth de DXCommandmode), por
  lo que set/sshkey no puede registrarla. Usar claves ed25519 o ECDSA.
  Nota: el numero en un nombre como libssh.so.4.10.5 es la version ABI de la
  biblioteca, no la version de libssh; consultar la version con
  "dpkg -s libssh-4 | grep Version".

Resolucion de problemas
  * "Permission denied (publickey)": la clave no esta registrada para ese
    indicativo exacto (como sysop: show/sshkey INDICATIVO) o el agente envio
    otra clave (usar -i FICHERO -o IdentitiesOnly=yes).
  * El par del nodo figura como inconsistente en el debug: la parte publica y
    la privada guardadas no coinciden; no se sustituyo nada. Usar set/sshnodekey
    replace tras revisar la copia de seguridad.
  * Enlace "key_denied": el nodo remoto no tiene registrada la clave publica de
    este nodo para el indicativo del nodo local. La identidad del servidor
    (known_hosts) ya se habra aprendido; el fallo es de autenticacion. Comparar
    show/sshnodekey en el emisor con show/sshkey INDICATIVO-EMISOR en el
    receptor (huellas, indicativo completo y "auth key" en el script). No borrar
    known_hosts como remedio: no lo soluciona.
  * La politica nativa de entradas repetidas (TML) limita las entradas
    rapidas de un mismo indicativo; no se modifica y tambien aplica a claves.
