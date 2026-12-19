# Usá tus agentes de otra PC en T3 Code

Esta versión de prueba deja T3 Code y el proyecto en tu Mac. La otra PC ejecuta los
programas que ya tienen sesión iniciada. Para empezar, usá una carpeta de prueba con un
archivo de texto. Una vez que verifiques las dos direcciones, podés habilitar Mirai.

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
- El paquete de Linux incluye la CLI. Para usar la bandeja en Linux, compilala según la
  [guía de Eco](README.md#eco-tray-and-login).
- Si la app no encuentra un ejecutable, podés indicarle una ruta absoluta en el entorno del
  proceso que inicia Eco con `ECO_AGENT_PYTHON`, `ECO_AGENT_CODEX`, `ECO_AGENT_CLAUDE` o
  `ECO_AGENT_AGY`. Reiniciá el proceso después del cambio.

Ambas versiones usan la configuración de Eco del usuario, por defecto `~/.eco`. Antes de
volver a una versión anterior, **revocá el permiso de agentes con esta versión**. Eco 0.11
no entiende el registro nuevo en la política de acceso.

## 2. Conectá las dos casas

Eco no genera un enlace de invitación. **Si ya figura Two-way en Devices**, conservá el
emparejamiento. Usá los nombres que aparecen en cada equipo en lugar de `casa` y `mac`.
Dejá ambos equipos encendidos, con Eco en ejecución y el rol **Guest** en ambos sentidos.

**Si es la primera vez**, las dos PCs deben poder comunicarse directamente. Podés hacerlo
antes de llevar la otra PC a su casa o por una red privada que conecte ambos domicilios.
Iniciá los dos servidores. En la Mac, elegí **Devices → Pair computer**, escribí un nombre
y la IP y el puerto accesibles del servidor de la otra PC. Elegí **Pair both ways**.
Compará los ocho dígitos en ambas pantallas y aceptá en la otra PC solo si coinciden.
El código sirve para verificar esa conexión. No se puede ingresar más tarde como invitación.

**Si usás una VM como coordinador**, debe tener habilitadas las claves públicas de los
dos equipos. Configurá el coordinador en ambas PCs según la [guía de red](relay.md) y
consultá `eco relay status` en cada una. La VM ayuda a equipos ya emparejados a encontrarse.
El tráfico del proyecto viaja por UDP directo. El puerto de registro de Internet no admite
el emparejamiento inicial. Si un router impide la conexión directa, la VM no retransmite
la sesión. Comprobá las dos direcciones con `eco --host casa --pc route` en la Mac y
`eco --host mac --pc route` en la otra PC.

## 3. Pedí los agentes desde tu Mac

1. **En la Mac**, elegí **Folders → Add folder** y agregá la raíz del proyecto con el
   nombre `mirai`. En **Devices → casa → Access to this computer → mirai**, otorgale a
   esa PC el permiso de carpeta. Elegí **Read only** para probar. Para editar y correr
   tests elegí **Custom**, activá lectura, escritura y ejecución y poné el servidor en
   **Run**. Dejá túneles, GPU y Full PC desactivados. Elegí un plazo y guardá el permiso.
2. **En la Mac**, elegí **Devices → casa → Agents for T3 Code → Request agents → mirai**.
   Solo aparecen carpetas locales con permiso vigente para esa PC. También podés ejecutar
   `eco --host casa --share mirai agents request`. Podés cancelar mientras esperás.
3. **En la otra PC**, dejá el servidor de Eco Control en **Read**. El ícono cambia a
   amarillo. Abrí Eco, verificá el dispositivo y la carpeta y elegí **Codex**, **Claude
   Code** o **Antigravity** en cualquier combinación. **Share limits** permite mostrar
   las cuotas. Incluso con esa opción apagada, los prompts pueden consumir la suscripción.
   Elegí la duración y confirmá con **Allow** o rechazá con **Deny**. Si nadie responde
   en cinco minutos, la solicitud vence y tenés que enviarla otra vez.
4. **En la Mac**, elegí **List agents** para consultar las sesiones y los modelos
   disponibles. T3 solo hace falta en esta máquina.

**Once** sirve para la conexión actual. Podés hacer varias consultas y enviar varios
prompts por esa conexión. Al reconectar necesitás otra autorización. **12 hours**,
**1 day** y **1 week** cuentan desde la aprobación en la PC de las cuentas. Reconectarte
no reinicia el plazo. Al vencer se corta la sesión de agentes aunque esté abierta.
**Always** dura hasta que revoques el permiso. La carpeta tiene un plazo independiente.
Si vence primero, los agentes pierden el acceso al proyecto aunque sigan visibles.

**Si va a quedar sola la otra PC**, podés habilitar el acceso de antemano en
**Devices → mac → Access to this computer → Share agents…**. En **Guest folder** poné
`mirai`, elegí el plazo y presioná **Allow all three**. El plazo empieza en ese momento.
Para elegir agentes por terminal, por ejemplo por 12 horas sin compartir las cuotas, usá
`eco --host mac --share mirai agents allow --for 12h --no-usage codex claude`. La
activación manual reemplaza el permiso anterior. Si dejás el campo vacío u omitís
`--share`, se admiten todas las carpetas que tu Mac le otorgue a esa PC.

## 4. Agregá los proveedores en T3 Code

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

Para las otras dos entradas cambiá solo la última fila por `claude` o `agy`. Los modelos
aparecen al consultar cada agente. Abrí en T3 la raíz exacta de la carpeta compartida.
Empezá con el modo **Supervised** para revisar ediciones y comandos.

**Prueba inicial**. Pedile al agente que liste los archivos de la raíz y lea un archivo de
prueba. Después de habilitar escritura, pedile que cree `prueba-eco.txt` con el texto
`Funciona`. Revisá la solicitud en T3 y comprobá que el archivo aparece en tu Mac.
Si el hilo usa otro directorio o un worktree aparte, Eco bloquea el envío del prompt.

## 5. Mostrá las cuotas

Si habilitaste **Share limits**, en la Mac elegí **Devices → casa → Subscription limits for T3 → Start source** y después
**Copy URL**. En T3 abrí **Settings → Providers → Usage providers → Add HTTP source**,
pegá `http://127.0.0.1:9843/usage` y consultá **Usage → Limits**. La primera lectura puede
tardar unos segundos. Eco consulta cada minuto. Al salir de Eco Control, se detiene la fuente.

Son los límites que informa cada CLI. Si una cuenta no devuelve datos, queda sin barra.
Para asociar los límites a un hilo específico o exigir un token local, consultá
[las opciones de la CLI](agents.md#subscription-limits).

## Qué conviene tener presente

- El permiso de carpeta es común a los agentes de la otra PC. Si le habilitás ejecución,
  esa PC puede ejecutar comandos con ese permiso incluso por fuera de T3. Concedelo solo a
  equipos propios. Evitá compartir secretos, archivos `.env` o claves dentro del proyecto.
- Los prompts, el contenido leído y la salida de comandos pueden llegar a la otra PC y al
  proveedor del modelo. Las CLI pueden guardar historial, caché o registros allí. Eco no
  necesita exportar las credenciales. El acceso dura mientras la sesión del proveedor siga
  vigente. Conviene recuperar las cuentas por sus canales oficiales.
- Antigravity es experimental. Se verificó el arranque con perfil temporal y permisos
  estrictos. El ciclo completo se probó con un simulador. Para una primera prueba usá
  Codex o Claude.
- Para cortar el acceso a las cuentas, en la otra PC abrí **Devices → mac → Access to
  this computer** y elegí **End agent access** para una conexión o **Revoke agents**
  para un permiso guardado. También podés ejecutar `eco --host mac agents revoke`.
  Para cortar el acceso al proyecto, revocá la carpeta en la Mac. Hacé ambas cosas si
  dejás de usar la conexión.
