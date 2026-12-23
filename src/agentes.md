# Usá tus agentes de otra PC en T3 Code

Esta versión de prueba deja T3 Code y el proyecto en tu Mac. La otra PC ejecuta los
programas que ya tienen sesión iniciada. Los archivos, los comandos y los servidores MCP
siempre se usan en tu Mac.

## Lo más corto: que un amigo te preste su cuenta

Esteban te presta los agentes de su PC para usarlos en **cualquier carpeta** de la tuya. Nadie abre
una terminal, y él no tiene que estar frente a su PC cuando te conectás.

1. **Esteban** abre Eco y elige **Devices → Invite friend → Use my AI agents**. Marca los agentes, cuánto
   dura el acceso y hasta cuándo sirve el código. Con **Create & copy** lo copia y te lo manda por un
   chat privado.
2. **Vos** abrís Eco y elegís **Devices → Pair computer → Enter code**. Tocá **Paste** y **Connect**. No hay
   dígitos para comparar ni nada que aprobar del otro lado.
3. **Vos** tocás **Add to T3 Code**. Listo.

La PC de Esteban tiene que estar prendida y con Eco aceptando conexiones. El código es una contraseña:
sirve **una sola vez**, vence, y quien lo tenga recibe lo que Esteban eligió. Lo puede anular con
**Revoke** en **Devices → Open invites** mientras nadie lo haya usado. Si están en casas distintas, Esteban
necesita un [coordinador](relay.md) configurado en **This PC → Advanced**. El tuyo se configura solo con
el código. Con el mismo botón puede compartir una carpeta o dar acceso completo a su PC.

Si las PCs ya están vinculadas, como indica el [punto 2](#2-conectá-las-dos-casas), también alcanza
con un comando en cada una.

```sh
# En la PC de Esteban. El nombre es el que su Eco muestra para tu equipo.
eco --host tomas agents allow claude codex agy

# En tu PC
eco --host esteban t3 add
```

En T3 Code te aparecen **Claude · esteban**, **Codex · esteban** y **Antigravity · esteban**.

- **Cualquier carpeta o worktree**. Cada hilo trabaja en la carpeta que tiene abierta.
- **Imágenes** en los mensajes, y el agente puede mirar las del proyecto.
- **Esfuerzo** al lado del modelo, con los niveles que acepta cada uno, de bajo a máximo.
- **Comandos largos**, de 5 minutos o hasta 60 si el agente lo pide. **Stop** los corta en el acto.
- **Subagentes en tus otras PCs**. El agente usa los servidores MCP de tu T3 Code, incluido el
  propio, así que puede delegar tareas a otros agentes, worktrees y equipos que tengas vinculados.
- **Retoma la conversación** si se corta la conexión, si frenás una respuesta o si reiniciás T3.

En la PC de Esteban los agentes no pueden abrir sus archivos, su terminal ni su pantalla. Con
`eco --host tomas agents revoke` termina el permiso y se borran las conversaciones guardadas
en su PC. Si el nombre no coincide, el primer comando muestra los equipos vinculados. También
podés usar la clave pública en lugar del nombre. Para un plazo fijo agregá `--for 12h`, `1d` o
`1w` después de `allow`.

El resto de la guía explica la vinculación y la variante limitada a **una carpeta compartida**
con `--share`. Para esa variante, empezá con una carpeta de prueba con un archivo de texto.

| Equipo | Nombre de ejemplo que le puso el otro equipo | Qué necesita |
| --- | --- | --- |
| Tu Mac | `mac` | T3 Code, Eco, Python 3.9 o superior y la carpeta local |
| PC de las cuentas | `casa` | Eco, Python 3.9 o superior y las CLI `codex`, `claude` o `agy` con sesión iniciada |

## 1. Abrí esta versión de Eco en ambos equipos

Cerrá la bandeja de Eco anterior cuando no haya trabajos en curso. Conservá la instalación y
las sesiones de los proveedores. Usá la misma cuenta del sistema que ya tiene las sesiones.

- En Mac con Apple Silicon, abrí `Eco.app` desde una ubicación estable. La compilación local
  tiene firma ad hoc. Para T3 vas a necesitar el ejecutable `Eco.app/Contents/MacOS/eco`.
- En Windows x64, extraé todo el ZIP en una carpeta propia y ejecutá `eco-tray.exe`.
  Conservá `eco.exe`, `eco-agents` y las DLL juntos. Python debe estar en el PATH como
  `python.exe`. Usá las versiones nativas de los agentes. Git Bash hace falta si Windows
  también va a ejecutar comandos del proyecto.
- En Linux x64, extraé el archivo y ejecutá `./eco-tray`. El paquete incluye la CLI,
  la bandeja, el visor y el servidor de escritorio. Consultá las dependencias en
  `Start.txt`. El paquete Linux ARM64 para el coordinador incluye solo la CLI.
- Si la app no encuentra un ejecutable, podés indicarle una ruta absoluta en el entorno del
  proceso que inicia Eco con `ECO_AGENT_PYTHON`, `ECO_AGENT_CODEX`, `ECO_AGENT_CLAUDE` o
  `ECO_AGENT_AGY`. Reiniciá el proceso después del cambio.

Ambas versiones usan la configuración de Eco del usuario, por defecto `~/.eco`. Antes de
volver a una versión anterior, **revocá el permiso de agentes con esta versión**. Eco 0.11
no entiende el registro nuevo en la política de acceso.

## 2. Conectá las dos casas

Si ya ves **Two-way** en **Devices**, pasá al punto 3. Para vincularlas por primera vez,
abrí Eco e iniciá los dos servidores. Usá la misma versión en los dos equipos.

1. **En tu Mac**, abrí **Devices → Pair computer → Create code**.
   - **En la misma red**, elegí **Same network**. El descubrimiento usa la red local
     IPv4, sin la VM. Ambos servidores deben usar el mismo puerto (por defecto 8443)
     y la red debe permitir difusión UDP entre los equipos.
   - **En casas distintas**, elegí **Another network** después de configurar el
     coordinador como se indica abajo.
2. **En la PC de las cuentas**, abrí **Devices → Pair computer → Enter code**.
   Escribí los ocho caracteres que ves en la Mac y pulsá **Connect**. Podés omitir el
   guion y usar minúsculas. El nombre es opcional. El código se usa una sola vez y
   vence a los cinco minutos de crearlo, incluso si te queda pendiente la aprobación.
3. **Compará los ocho dígitos de verificación** que ahora aparecen en las dos pantallas.
   Solo tenés que mirarlos. Si coinciden y reconocés la PC, aceptá en la Mac con
   **Pair both ways**. Si difieren o la solicitud es inesperada, elegí **Deny**.

Podés dictar el código por teléfono y comparar los dígitos en la misma llamada. No hace
falta pegar un enlace ni abrir WhatsApp Web. Alguien con acceso a la otra pantalla debe
poder leerla y operar Eco durante esos minutos. **Cancel code** retira la invitación.
El emparejamiento agrega los equipos nuevos como **Guest**. Los permisos para usar
carpetas y agentes se otorgan aparte. Reemplazá `casa` y `mac` por los nombres de **Devices**.

**Configuración inicial entre casas.** Una VM puede actuar como coordinador si
ejecuta esta versión de Eco y admite las claves públicas de ambos servidores. En cada
PC, `eco identity` muestra la clave pública después de iniciar el servidor. Conservá
`server.key` en su equipo. Seguí la [guía de red](relay.md) para admitir las claves,
configurar el mismo coordinador en las dos PCs y reiniciar ambos servidores.
Comprobá `eco relay status`. La VM ayuda a encontrarse y los datos viajan directamente
entre las PCs. Si los routers impiden el UDP directo, la VM no retransmite la sesión.
Una vez vinculadas, verificá `eco --host casa --pc route` en la Mac y
`eco --host mac --pc route` en la otra PC.

Si la red o el firewall bloquea las respuestas a la difusión local, usá **Pair computer →
IP address** con una dirección accesible. Para la conexión en ambos sentidos, cada equipo
debe poder recibir tráfico del otro en su puerto de Eco. Si ambas PCs están detrás del
mismo router, la conexión por Internet también depende de que el router admita el retorno
hacia su propia IP pública.

## 3. Pedí los agentes desde tu Mac para una carpeta

Este paso no hace falta si el dueño de la otra PC ya usó `agents allow` sin `--share`.

1. **En la Mac**, elegí **Folders → Add folder** y agregá la raíz del proyecto con el
   nombre `mirai`. En **Devices → casa → What you allow casa → mirai**, otorgale a
   esa PC el permiso de carpeta. Elegí **Read only** para probar. Para editar y correr
   tests elegí **Custom** y activá lectura, escritura y ejecución. Si el límite de tu Mac
   lo impide, Eco te lo avisa ahí mismo y podés subirlo con **Raise limit**. Dejá túneles y GPU
   desactivados. Elegí un plazo y guardá el permiso.
2. **En la Mac**, elegí **Devices → casa → Ask to use agents → mirai**.
   Solo aparecen carpetas locales con permiso vigente para esa PC. También podés ejecutar
   `eco --host casa --share mirai agents request`. Podés cancelar mientras esperás.
3. **En la otra PC**, dejá activado **Allow connections to this computer**. El ícono cambia a
   amarillo. Abrí Eco, verificá el dispositivo y la carpeta y elegí **Codex**, **Claude
   Code** o **Antigravity** en cualquier combinación. **Share limits** permite mostrar
   las cuotas. Incluso con esa opción apagada, los prompts pueden consumir la suscripción.
   Elegí la duración y confirmá con **Allow** o rechazá con **Deny**. Si nadie responde
   en cinco minutos, la solicitud vence y tenés que enviarla otra vez.
4. **En la Mac**, elegí **Check availability** para consultar las sesiones y los modelos
   disponibles. T3 solo hace falta en esta máquina.

**Once** sirve para la conexión actual. Podés hacer varias consultas y enviar varios
prompts por esa conexión. Al reconectar necesitás otra autorización. **12 hours**,
**1 day** y **1 week** cuentan desde la aprobación en la PC de las cuentas. Reconectarte
no reinicia el plazo. Al vencer se corta la sesión de agentes aunque esté abierta.
**Always** dura hasta que revoques el permiso. La carpeta tiene un plazo independiente.
Si vence primero, los agentes pierden el acceso al proyecto aunque sigan visibles.

**Si va a quedar sola la otra PC**, podés habilitar el acceso de antemano en
**Devices → mac → What you allow mac → Let it use them…**. En **Its folder** elegí
**Any folder**, o **Only one folder** y escribí `mirai`. Elegí el plazo y presioná **Allow all three**. El plazo empieza en ese momento.
Para elegir agentes por terminal, por ejemplo por 12 horas sin compartir las cuotas, usá
`eco --host mac --share mirai agents allow --for 12h --no-usage codex claude`. La
activación manual reemplaza el permiso anterior. Con **Any folder**, o si omitís
`--share`, podés usar los agentes en cualquier carpeta de tu Mac, sin compartirla.

## 4. Agregá los agentes a T3 Code

En tu Mac elegí **Devices → casa → Add to T3 Code**. Eco agrega un proveedor por cada agente
aprobado, por ejemplo **Codex · casa**, y T3 los detecta sin reiniciarse. Si compartiste las
cuotas, también agrega la fuente. Si el permiso es para una carpeta, abrí en T3 su raíz exacta.

Eco guarda antes una copia de la configuración de T3 y solo cambia lo que agregó. Si movés Eco o
aprobás otra carpeta u otros agentes, elegí **Update T3 Code**. **Remove from T3 Code** los
quita de T3, aunque no revoca los permisos en ninguna de las dos PCs. Por terminal usá
`eco --host casa t3 add` y `eco --host casa t3 remove`.

### Si preferís hacerlo a mano

En tu Mac abrí **Settings → Providers → Add provider → Show more → Local ACP command**.
Creá una entrada por agente. El ejecutable es la ruta absoluta del **nuevo** `eco` de tu Mac.
Si dejaste la app en `~/Applications/Eco.app`, usá la ruta completa dentro de tu carpeta
personal, por ejemplo `/Users/tuusuario/Applications/Eco.app/Contents/MacOS/eco`.

Para **Eco · Codex · casa**, cargá **un argumento por fila**, sin comillas.

```text
--host
casa
--share
mirai
acp
codex
```

Para usarlo en cualquier carpeta, no pongas las filas `--share` y `mirai`.
Para las otras dos entradas cambiá solo la última fila por `claude` o `agy`. Los modelos
aparecen al consultar cada agente. Abrí en T3 la raíz exacta de la carpeta compartida.
Empezá con el modo **Supervised** para revisar ediciones y comandos.

**Prueba inicial**. Pedile al agente que liste los archivos de la raíz y lea un archivo de
prueba. Después de habilitar escritura, pedile que cree `prueba-eco.txt` con el texto
`Funciona`. Revisá la solicitud en T3 y comprobá que el archivo aparece en tu Mac.
Con `--share`, si el hilo usa otro directorio o un worktree aparte, Eco bloquea el prompt.

## 5. Mostrá las cuotas

Si habilitaste **Share limits**, **Add to T3 Code** ya configuró la fuente. Consultá
**Usage → Limits** en T3. La primera lectura puede tardar unos segundos y después se actualiza
cada cinco minutos mientras Eco Control esté abierto.

Son los límites que informa cada CLI. Si una cuenta no devuelve datos, queda sin barra.
Para asociar los límites a un hilo específico o exigir un token local, consultá
[las opciones de la CLI](agents.md#subscription-limits).

## Qué conviene tener presente

- Sin `--share`, las herramientas de archivos no salen de la carpeta del hilo, pero un comando
  corre con tu usuario, como el de un agente local. Usá **Supervised** si querés revisar cada
  edición, cada comando y cada uso de un servidor MCP.
- Eco nunca envía a la otra PC los comandos, direcciones ni claves de tus servidores MCP. Solo
  manda el nombre, la descripción y los parámetros de cada herramienta, y sus resultados.
- Los permisos son por equipo. Una PC puede controlarte y otra no. En **This PC** ves qué puede
  hacer cada una. El acceso completo, ver la pantalla, las carpetas y los agentes son permisos
  separados que podés combinar. Si `casa` ya tiene acceso completo a tu Mac no hace falta darle
  la carpeta aparte, pero sí tenerla en **Folders**. Sus agentes igual trabajan solo en ella.
- El permiso de carpeta es común a los agentes de la otra PC. Si le habilitás ejecución,
  quien use esa PC puede abrir la carpeta y ejecutar comandos en ella incluso por fuera de T3.
  Dalo solo a gente de confianza. Si puede escribir, podría cambiar un script que después ejecutes
  vos con todos tus permisos. Evitá compartir secretos, archivos `.env` o claves dentro del proyecto.
- Los prompts, el contenido leído y la salida de comandos pueden llegar a la otra PC y al
  proveedor del modelo. Las CLI pueden guardar historial, caché o registros allí. Eco no
  necesita exportar las credenciales. El acceso dura mientras la sesión del proveedor siga
  vigente. Conviene recuperar las cuentas por sus canales oficiales.
- Antigravity es experimental. Se probó con una sesión real de la CLI 1.6.1 y el modelo
  Gemini Neon (Low) en macOS. Eco admite únicamente respuestas estructuradas del perfil
  temporal. Si el proveedor responde con texto libre, Eco detiene la operación.
- Para cortar el acceso a las cuentas, en la otra PC abrí **Devices → mac → What you
  allow mac** y elegí **End agent access** para una conexión o **Revoke agents**
  para un permiso guardado. También podés ejecutar `eco --host mac agents revoke`.
  Para cortar el acceso al proyecto, revocá la carpeta en la Mac. Hacé ambas cosas si
  dejás de usar la conexión.
