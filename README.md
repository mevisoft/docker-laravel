# Imagen genérica de deploy para Laravel

Una sola imagen Docker que clona tu proyecto Laravel desde GitHub al arrancar y
lo sirve con FrankenPHP, más el planificador y un worker de colas.

La imagen no contiene código de aplicación: sirve para cualquier proyecto
Laravel.

## Uso

```bash
cp .env.example .env
echo "base64:$(openssl rand -base64 32)"   # pega el resultado en APP_KEY
# edita GIT_REPO, GITHUB_PAT (si es privado) e IMAGE
docker compose up -d
```

Servicios: `init` (clona e instala, corre una vez), `app` (FrankenPHP en `APP_PORT`),
`schedule` (`schedule:run` cada minuto), `queue` (`queue:work`).

## Despliegues sin downtime

Cada despliegue construye un **release nuevo** en `/app/releases/<id>` sin tocar
el que está sirviendo, y solo al final cambia el symlink `/app/current` de forma
atómica. No hay modo mantenimiento ni 503, así que la app puede recibir webhooks
mientras se actualiza.

```
/app/releases/<id>/   código + vendor + public/build de cada despliegue (se conservan 3)
/app/current          symlink al release activo (el docroot es /app/current/public)
/app/storage          volumen compartido; cada release lo enlaza
```

Para desplegar código nuevo:

```bash
docker compose run --rm init            # construye el release y cambia current
docker compose up -d --no-deps app      # solo si cambió la imagen o variables PHP_*/SERVER_*
```

- **No uses `docker compose up -d` para desplegar código:** si recrea `app`, este
  espera a que termine el init. `run --rm init` no toca los contenedores en marcha.
- **Migraciones compatibles hacia atrás** (expand/contract). Corren *antes* del
  swap, con el release anterior todavía sirviendo, y los workers terminan sus
  jobs con el código viejo. Renombrar o borrar una columna en un solo despliegue
  rompe a la versión anterior durante ese tramo.
- **Si el init falla**, el release a medias se borra y `current` no cambia: la
  app sigue con la versión anterior.
- **Rollback manual** a un release anterior (`ls /app/releases`):
  ```bash
  docker compose run --rm --no-deps app sh -c 'cd /app && ln -sfn releases/<id> current.tmp && mv -T current.tmp current && php current/artisan queue:restart'
  ```
- **Un cambio de imagen** (nueva versión de PHP, extensiones, Caddyfile) sí obliga
  a recrear `app`: son unos segundos de corte. El código no.
- **FrankenPHP no ve el cambio de `current` por sí solo:** resuelve el symlink una
  vez al arrancar y sigue sirviendo el release viejo (`No input file specified`
  cuando la poda lo borra; [php/frankenphp#2266](https://github.com/php/frankenphp/issues/2266),
  y `resolve_root_symlink false` no lo evita). Por eso el servicio `app` vigila
  `current` y, al cambiar, ejecuta `frankenphp reload --force` sobre un socket
  admin interno (`/tmp/caddy-admin.sock`): recarga sin cortar peticiones, unos
  3 s después del swap. `CADDY_ADMIN=off` lo desactiva (y entonces hay que
  reiniciar `app` tras cada despliegue). Si ves ese error, `docker compose restart app`
  lo arregla al momento.
- Apache lee `current` en cada petición; `realpath_cache_ttl=2` y
  `opcache.revalidate_path=1` hacen que PHP vea el cambio en segundos (con el
  valor por defecto, 120 s, seguía sirviendo el release anterior). Ajustable con
  `PHP_REALPATH_CACHE_TTL`.
- Cada release tiene rutas nuevas, así que OPcache crece con cada despliegue:
  sube `PHP_OPCACHE_MEMORY`/`PHP_OPCACHE_MAX_FILES` o reinicia `app` de vez en cuando.
- Disco: hasta 4 copias de `vendor`, `node_modules` y `.git`.

### Migrar desde la versión anterior (sin releases)

1. `docker compose run --rm init` con la imagen nueva: construye `releases/` mientras
   los contenedores viejos siguen sirviendo `/app/public`.
2. `docker compose up -d`: un único reinicio de `app`; prográmalo para un momento en
   que puedas perder un instante de webhooks.
3. Borra a mano lo que quedó suelto en la raíz de `/app` (código viejo y su `.git`),
   salvo `releases`, `current` y `storage`, y elimina `storage/framework/down` si
   existe de un despliegue viejo.
4. Quita `SERVER_ROOT=/app/public` de tu `.env` si lo tenías: el nuevo es
   `/app/current/public`.
5. **No vuelvas a ejecutar `init` con la imagen vieja** sobre este layout: su
   `git clean` en `/app` borraría `releases/` y `current`.

Escalar workers: `docker compose up -d --scale queue=3`

## Configuración

Todas las variables están documentadas en `.env.example`. Las principales:

| Variable | Qué hace |
|---|---|
| `GIT_REPO` | `owner/repo` o URL completa. Obligatoria |
| `GITHUB_PAT` | Repositorios privados, y también dependencias privadas de Composer y de GitHub Packages (npm/pnpm/yarn) |
| `REDEPLOY_STRATEGY` | `update` parte de una copia del release activo (conserva `vendor`, `node_modules` y `public/build`, así composer y npm son incrementales); `fresh` construye el release desde cero y reinstala todo |
| `BUILD_ASSETS` | `true` compila los assets con el gestor que indique tu lockfile (pnpm, yarn o npm) |
| `RUN_MIGRATIONS` | `true` corre `php artisan migrate --force` |
| `APP_ENV` | `production` instala sin dev-dependencies y cachea config |

**El `.env` lo leen Compose y Laravel a la vez:** sin comillas por defecto, y
nunca `#` a mitad de línea. Un valor que contenga espacios (como `QUEUE_OPTS`)
sí debe ir entrecomillado: el parser dotenv de Laravel rechaza espacios sin
comillas, y Compose las retira antes de pasar la variable al contenedor.

### Producción: comportamiento a tener en cuenta

- **`GITHUB_PAT` solo llega al servicio `init`**; `app`, `queue` y `schedule` lo
  reciben vacío.
- **Límite de subida:** `PHP_POST_MAX_SIZE` fija también el `max_size` de Caddy
  (salvo que definas `CADDY_MAX_SIZE`); sube `PHP_UPLOAD_MAX_FILESIZE` y
  `PHP_POST_MAX_SIZE` juntos.
- **Apache:** `APACHE_MAX_REQUEST_WORKERS` (25) limita los procesos prefork;
  calcúlalo como RAM disponible / `PHP_MEMORY_LIMIT`.
- **Queue:** `stop_grace_period` (120s) debe ser mayor que el `--timeout` de `QUEUE_OPTS`.
- **Node:** `--build-arg NODE_MAJOR=24` cambia la versión (22 por defecto).
- **ffmpeg, ffprobe y node** vienen en la imagen (ffmpeg fijado por digest).
- **yt-dlp:** `YTDLP_VERSION=2026.08.19` (o `latest`) en el `.env` lo instala el
  `init` en el volumen `app_bin`; cambiar la variable y redesplegar lo actualiza
  sin rebuild. El hash se verifica contra el `SHA2-256SUMS` de ese release. Vacio,
  no se instala. La imagen ya trae `/etc/yt-dlp.conf` con `--js-runtimes node`.
- **Binarios extra:** `EXTRA_TOOLS="nombre|https://url|sha256,..."` los descarga
  el `init` al volumen `app_bin`, que `app`, `queue` y `schedule` montan de solo
  lectura y va en el `PATH`. El sha256 es obligatorio y un hash que no coincide
  aborta el init; solo HTTPS.
- Las URLs `git@...` no funcionan (la imagen no trae cliente SSH ni claves): usa HTTPS + PAT.

## Base de datos

Por defecto SQLite en `/data/database.sqlite`, un volumen separado del código,
para que `REDEPLOY_STRATEGY=fresh` no se lleve tus datos por delante. Para usar
MySQL o PostgreSQL, cambia `DB_CONNECTION` y apunta `DB_HOST` a un servidor
externo: este compose no levanta bases de datos.

## HTTPS

FrankenPHP escucha HTTP plano en el puerto 3000. Pon Nginx, Traefik o Cloudflare
delante para el TLS, y configura `TrustProxies` en tu aplicación.

La configuración del servidor vive en el `Caddyfile` del repositorio, que se
copia a `/etc/frankenphp/Caddyfile` dentro de la imagen: trae compresión
(zstd/br/gzip), un límite de tamaño de petición ajustable con `CADDY_MAX_SIZE`
y `auto_https off`, porque el TLS lo resuelve el proxy de delante. `SERVER_NAME`
vale `:3000` por defecto; si lo cambias, ajusta también el puerto del compose.

## Publicar la imagen

Configura `REGISTRY`, `IMAGE_NAME` y `TAG` en el `.env`, y:

```bash
./build.sh                    # construye en local con el TAG del .env
./build.sh v1.2.0             # construye en local con un tag concreto
PUSH=true ./build.sh v1.2.0   # publica, preguntando antes
PUSH=true YES=1 ./build.sh    # publica sin preguntar (scripts, CI)
```

**Publicar no es el comportamiento por defecto.** Subir una imagen a un registry
es irreversible en la práctica, así que hay que pedirlo con `PUSH=true` y
confirmarlo. Sin terminal donde preguntar, el script aborta salvo que pases
`YES=1`.

Funciona igual con GHCR (`REGISTRY=ghcr.io`) y Docker Hub
(`REGISTRY=docker.io`); haz `docker login` al registry antes.

## Publicar desde GitHub Actions

El workflow manual `.github/workflows/build-publish.yml` (Actions → *Build & publish image* → Run workflow) construye y publica en `ghcr.io/<owner>/<repo>`:

| Input | Valores |
|---|---|
| `tag` | obligatorio, p. ej. `v1.2.0` (con `apache` queda `v1.2.0-apache`) |
| `variant` | `frankenphp` / `apache` |
| `php_version` | `8.3` / `8.4` / `8.5` |
| `node_major` | `22` / `24` |
| `platforms` | `linux/amd64`, `linux/arm64` o `both` |

Con `both` cada arquitectura se construye en su runner nativo (amd64 y arm64, sin QEMU) y un job final une ambas en un único tag multi-arch. Los runners arm64 son gratuitos solo en repos públicos. Desde la CLI:

```bash
gh workflow run build-publish.yml -f tag=v1.2.0 -f variant=apache -f php_version=8.4 -f node_major=22 -f platforms=both
```

Localmente, `build.sh` acepta `PHP_VERSION` y `NODE_MAJOR` como variables de entorno.

## Tests

```bash
./tests/test_entrypoint.sh   # funciones del entrypoint, sin Docker, rápido
./smoke-test.sh              # end-to-end contra laravel/laravel, varios minutos
```

`smoke-test.sh` acepta `SMOKE_REPO` y `SMOKE_BRANCH` para apuntar a otro
proyecto en lugar del esqueleto oficial:

```bash
SMOKE_REPO=LaravelDaily/Laravel-13-Teams-Demo SMOKE_BRANCH=main ./smoke-test.sh
```

Por defecto usa `laravel/laravel` (rama `13.x`), que no trae
`package-lock.json` ni `composer.lock` y ejercita la rama `npm install` del
`init`. `LaravelDaily/Laravel-13-Teams-Demo` es un proyecto real que sí
comitea ambos lockfiles y ejercita la rama `npm ci`.
