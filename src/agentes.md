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

## 2. Verificá la conexión de ida y vuelta

En **Devices** buscá la etiqueta **Two-way**. Si todavía no están vinculados, iniciá ambos
servidores, elegí **Pair computer**, verificá que coincidan los ocho dígitos y usá
**Pair both ways**. Mantené el rol **Guest** en las dos PCs y dejá desactivado el escritorio.
Usá los nombres que realmente figuran en cada equipo en lugar de `casa` y `mac`.

Si las máquinas están en casas distintas, el coordinador de Eco en la VM puede presentar a
dos equipos ya emparejados. Para esta versión hace falta una ruta UDP directa en los dos
sentidos. El emparejamiento inicial requiere conectividad directa. Verificá la ruta con
`eco --host casa route` en la Mac y `eco --host mac route` en la otra PC. Si falla una,
revisá [la configuración de red](relay.md) antes de configurar T3.

## 3. Habilitá una carpeta y las cuentas

1. **En tu Mac**, usá **Folders → Add folder** y agregá la carpeta exacta del proyecto con el
   nombre `mirai`. En **Devices → casa → Access to this computer → mirai** otorgá el permiso
   al dispositivo. Para empezar, elegí **Read only** por una hora. Para editar y correr tests,
   elegí **Custom**, activá lectura, escritura y ejecución, y poné el servidor en **Run**.
   Dejá túneles, GPU y Full PC desactivados. Una aprobación de conexión única no alcanza.
2. **En la PC de las cuentas**, dejá el servidor en **Read**. En **Devices → mac → Access to
   this computer → Share agents…** elegí **Allow all three**. Esto habilita el consumo de
   las suscripciones y la consulta de cuotas. No hace falta compartir carpetas de esa PC.
3. **En la Mac**, usá **Devices → casa → Agents for T3 Code → List agents** para comprobar
   qué programas encuentra Eco y cuáles informan una sesión activa.

Si querés habilitar solo Codex y Claude, ejecutá `eco --host mac agents allow codex claude`
en la PC de las cuentas. Cada activación reemplaza la lista previa para esa Mac.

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

En la Mac elegí **Devices → casa → Subscription limits for T3 → Start source** y después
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
- Para cortar el acceso a las cuentas, usá **Revoke agents** en la PC de las cuentas.
  Para cortar el acceso al proyecto, revocá la carpeta en la Mac. Hacé ambas cosas si
  dejás de usar la conexión.
