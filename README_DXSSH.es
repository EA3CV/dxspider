DXSpider — Transporte SSH: instalación, configuración y uso
==============================================================================
23 Dec 2026 — ea3cv — experimental

SSH es opcional. Los usuarios y enlaces Telnet existentes siguen
funcionando sin cambios; ambos transportes pueden habilitarse en puertos
TCP distintos. Esta funcionalidad es experimental. Utilizar inicialmente
en nodos de pruebas y comunicar incidencias. La revision independiente y
las pruebas prolongadas sobre enlaces reales de red siguen pendientes.

Requisitos: Linux, el usuario habitual de DXSpider sin privilegios root,
Mojolicious, libssh >= 0.10.6 (libssh.so.4) y FFI::Platypus >= 2.00.
No necesita un servidor OpenSSH ni un servicio systemd independiente.
No cambiar el usuario, grupo ni propietarios de la instalacion existente.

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

Para un enlace saliente por SSH, ambos extremos deben soportar el
protocolo de nodo correspondiente y el remoto debe ofrecer SSH.
Configurar el registro y contrasena DXUser del nodo remoto como siempre.
Habilitar una escucha SSH en el nodo local como se indica arriba,
tambien para enlaces SSH salientes. Obtener la clave publica del
servidor remoto a traves de un canal confiable y comprobar la huella.
En /spider/local_data/ssh/known_hosts, introducir la clave verificada
con el host y puerto reales de destino, por ejemplo:

   [remote.example.net]:7322 ssh-ed25519 BLOB_DE_CLAVE_PUBLICA_VERIFICADA

Sustituir por los datos de la clave publica real, no este marcador.
Nunca copiar la clave privada remota. Usar el mismo host en el script
de conexion. No desactivar la verificacion de identidad. Preferir IP
literales durante las pruebas: la latencia DNS y las direcciones IPv6
con zona siguen en revision.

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
Usar el comando CONNECT habitual para establecer el enlace, y LINKS o
STAT/CHANNEL para comprobarlo. Los scripts Telnet existentes siguen
siendo validos.

Si es necesario, desconectar el enlace SSH, recuperar su script Telnet
anterior, comentar solo la entrada SSH de local/Listeners.pm y reiniciar
DXSpider. Los puertos Telnet quedan intactos. Conservar las claves para
uso futuro. Revisar mensajes DXSSH en debug y transport=ssh o
transport=telnet en el log de conexiones. Un fallo de dependencia o
escucha SSH deberia dejar Telnet disponible; comunicar cualquier
comportamiento inesperado.
