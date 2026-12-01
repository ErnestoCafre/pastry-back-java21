# Keep-alive para Render Free

## El problema

Render suspende un web service del plan Free tras **15 minutos sin trafico entrante**
(antes eran 30; cambio en septiembre de 2025). El siguiente request lo despierta, pero
este backend tarda **~3 minutos** en volver a responder: es el "se muestra pagina de
carga" que menciona el README principal. Render documenta "about one minute"; medido
aca, entre el primer request y el primer 200 pasan 2,5-3,5 min (Docker + JVM + Flyway).
Para una demo de portfolio, esa espera es el primer contacto del visitante con el proyecto.

## Las restricciones que condicionan la solucion

Verificadas contra [render.com/docs/free](https://render.com/docs/free) el 27/11/2026.

| Limite del plan Free | Valor | Por que importa aca |
|---|---|---|
| Spin-down por inactividad | 15 min | El ping debe ser mas frecuente que eso (el cron usa 11 min) |
| Instance-hours | **750/mes por workspace** | 24/7 = **744 h** en un mes de 31 dias. Solo 6 h de margen, y el cupo es **compartido con todos los servicios Free del workspace**. Agotarlo suspende todo hasta el 1ro del mes siguiente |
| Postgres Free | **expira 30 dias despues de crearse**, con 14 dias de gracia para pasarlo a pago; despues Render borra la base | El backend no arranca sin base. Ningun keep-alive salva esto |
| Trafico anomalo | Render puede suspender un servicio Free que genere "un volumen de trafico inusualmente alto" | Un ping cada 11 min es volumen trivial; no hace falta ir mas agresivo |

**La consecuencia de diseno:** pinguear 24/7 es tecnicamente posible pero deja el cupo al
borde. Por eso el ping se limita a una **ventana horaria** (09:00-01:00 hora argentina,
~496 h/mes) en vez de correr todo el dia. El servicio duerme de madrugada, que es cuando
nadie mira la demo.

Si hay otro servicio Free en el mismo workspace con su propio keep-alive, los dos suman
contra las mismas 750 h.

## Por que se pinguea `/login`

`AuthController.login()` solo renderiza una plantilla Thymeleaf: **no toca la base de datos**.
Es el request mas barato que despierta el proceso, y ya es el `healthCheckPath` del
`render.yaml`. Pinguear `/api/v1/products` en cambio despertaria el pool de conexiones y
haria queries innecesarias en cada ping.

## Que se probo y que no funciono

| Origen del ping | Resultado |
|---|---|
| Cron de GitHub Actions cada 10 min | **No sirve.** Sobre 934 runs (17/07-10/10/2026): mediana de 63 min entre runs, p90 de 6 h; solo 10 de 933 intervalos bajo los 15 min. GitHub demora los schedules bajo carga y en un repo publico los desactiva tras 60 dias sin actividad (paso el 10/10/2026) |
| cron-job.org pingueando el servicio directo | **No sirve.** El 30/11/2026 los pings respondieron 200 mientras el servicio estaba despierto; a las 18:42 llego un 403 y desde ahi todos fueron **503 en ~2,5s**, respondidos por el borde de Render sin llegar a la app. El servicio se durmio y ningun ping lo desperto |
| Request desde una conexion residencial | **Funciona.** El mismo request, con el mismo User-Agent de cron-job.org, retuvo la conexion y desperto el servicio. Lo que Render rechaza es el origen (muy probablemente las IPs de cron-job.org, compartidas con miles de keep-alives), no el User-Agent |
| Runner de GitHub Actions | **Funciona** cuando corre: el historial de runs exitosos muestra cold starts completos |

## Los componentes

### 1. Cron local — el keep-alive principal

```bash
scripts/install-keepalive-cron.sh            # instala (o reemplaza) la entrada
scripts/install-keepalive-cron.sh status     # entrada activa, estado de crond y ultimo log
scripts/install-keepalive-cron.sh uninstall  # la quita
```

Instala en el crontab del usuario:

```
*/11 9-23,0 * * *  flock -n <lock> bash scripts/keep-alive.sh >> ~/.local/state/malva/keepalive.log
```

- `9-23,0` son las 09:00-00:59 en la zona horaria **de la maquina**. El instalador avisa si
  no es hora argentina; `keep-alive.sh` igual descarta los pings fuera de su ventana.
- `flock -n` evita que se superpongan dos ejecuciones durante un cold start.
- `*/11` corre en los minutos 0, 11, 22, 33, 44 y 55: el hueco maximo es de 11 min (5 al
  cambiar de hora), 4 min por debajo del corte de Render. `*/14`, el valor obvio, deja un
  solo minuto de margen.
- Solo toca su propia linea (la marca `# malva-keepalive`); el resto del crontab queda igual.

**El limite: solo funciona con la maquina prendida y sin suspender.** Con la PC apagada
la demo vuelve a dormirse, y el primer ping al volver es un cold start. En el log eso se
ve como uno o dos `FALLO intento N/3 ... tras 90s` seguidos de un `OK`: es esperable, el
servicio estaba despertando.

### 2. Opcional: cron-job.org disparando el workflow — cobertura con la PC apagada

cron-job.org es puntual pero Render rechaza sus pings. GitHub Actions llega al servicio
pero su cron no es puntual. Combinados: cron-job.org no pinguea Render, **dispara el
workflow manual por la API de GitHub**, y el ping sale desde el runner.

1. Crear un token *fine-grained* en GitHub: solo el repo `pastry-back-java21`, permiso
   **Actions: Read and write**, nada mas. Ponerle vencimiento.
2. Job en cron-job.org:

| Campo | Valor |
|---|---|
| URL | `https://api.github.com/repos/ErnestoCafre/pastry-back-java21/actions/workflows/keep-alive.yml/dispatches` |
| Metodo | `POST` |
| Headers | `Authorization: Bearer <token>`, `Accept: application/vnd.github+json`, `X-GitHub-Api-Version: 2022-11-28` |
| Body | `{"ref":"main"}` |
| Schedule | minutos `0,11,22,33,44,55`; horas `9-23` y `0`; zona `America/Argentina/Buenos_Aires` |

GitHub responde `204` si el dispatch se acepto. Los minutos de Actions son gratis en un
repo publico. El token queda guardado en un servicio de terceros: por eso el alcance
minimo y el vencimiento.

### 3. `.github/workflows/keep-alive.yml` — despertar manual

Solo `workflow_dispatch`: Actions → *Wake Render (manual)* → *Run workflow* antes de una
demo, o el disparo automatico de la opcion 2. Usa `keep-alive.sh --force`.

### 4. `keep-alive.sh` / `keep-alive.ps1` — el ping en si

```bash
./keep-alive.sh              # un ping, respeta la ventana
./keep-alive.sh --force      # un ping ya mismo (despertarlo antes de una demo)
./keep-alive.sh --loop       # ping cada 10 min hasta Ctrl+C
```

```powershell
.\keep-alive.ps1
.\keep-alive.ps1 -Force
.\keep-alive.ps1 -Loop       # util mientras estas mostrando el proyecto a alguien
```

Cada ping hace hasta 3 intentos de 90s con 15s entre medio (300s en el peor caso): un
cold start de ~3 min cae en el segundo o tercer intento.

Los dos scripts cuentan 2xx y 3xx como servicio despierto y cualquier otra cosa como
fallo. Un 4xx en `/login` significa que la ruta se rompio, no que el ping sirvio.

Todo es configurable por variables de entorno en bash (`KEEPALIVE_URL`, `KEEPALIVE_START`,
`KEEPALIVE_END`, `KEEPALIVE_TZ`, `KEEPALIVE_INTERVAL`, `KEEPALIVE_TIMEOUT`,
`KEEPALIVE_ATTEMPTS`) y por parametros en PowerShell (solo `KEEPALIVE_URL` se lee
tambien del entorno).

## Lo que un keep-alive NO resuelve

Si el servicio no levanta, ningun ping lo arregla. Entre el 03/09/2026 y el 18/09/2026
fallaron todos los runs del cron: el servicio estuvo caido dos semanas. Ese patron (todos
los pings fallando durante dias, tambien desde una conexion residencial) no es spin-down.
El sospechoso principal es la **expiracion de los 30 dias del Postgres Free**: sin base,
Flyway falla, el health check de `/login` nunca pasa y Render devuelve 503. Se confirma en
el dashboard de Render, y hay 14 dias para actuar antes de que borre la base.

Un 503 rapido **solo desde cron-job.org** es otra cosa: es el rechazo del borde descrito
arriba, no una caida.
