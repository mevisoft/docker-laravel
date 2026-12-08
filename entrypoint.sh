#!/usr/bin/env bash
set -euo pipefail

repo_url() {
  local repo="$1" pat="${2:-}" path
  case "$repo" in
    git@*)                 printf '%s\n' "$repo"; return 0 ;;
    https://github.com/*)  path="${repo#https://github.com/}" ;;
    https://*|http://*)    printf '%s\n' "$repo"; return 0 ;;
    *)                     path="$repo" ;;
  esac
  path="${path%.git}"
  if [ -n "$pat" ]; then
    printf 'https://x-access-token:%s@github.com/%s.git\n' "$pat" "$path"
  else
    printf 'https://github.com/%s.git\n' "$path"
  fi
}

# Huella de todo lo que puede cambiar el resultado del build: resources entero
# (js, css y vistas Blade que Tailwind escanea), configs de vite/mix/tailwind/postcss
# y package.json con sus lockfiles. Solo ficheros TRACKEADOS (ls-files -s da el
# hash de cada blob): el propio build genera ficheros ignorados en resources/js
# (wayfinder) y con find la huella cambiaria despues de cada build.
assets_hash() {
  { git -C "$1" ls-files -s -- resources 'vite.config.*' \
      webpack.mix.js \
      'tailwind.config.*' 'postcss.config.*' package.json package-lock.json \
      pnpm-lock.yaml yarn.lock 2>/dev/null || true; } | cksum
}

validate_env() {
  local ok=0
  if [ -z "${GIT_REPO:-}" ]; then
    echo "ERROR: falta GIT_REPO (owner/repo o URL completa)" >&2
    ok=1
  fi
  if [ -z "${APP_KEY:-}" ]; then
    echo "ERROR: falta APP_KEY. Genera una con:" >&2
    echo '       echo "base64:$(openssl rand -base64 32)"' >&2
    ok=1
  fi
  return $ok
}

APP_DIR="${APP_DIR:-/app}"
DATA_DIR="${DATA_DIR:-/data}"

# Layout: /app/releases/<id> (codigo de cada despliegue), /app/current (symlink
# al release activo, se cambia de forma atomica) y /app/storage (volumen
# compartido, cada release lo enlaza). El init construye un release nuevo sin
# tocar el activo y solo al final cambia el symlink: no hay mantenimiento.
CUR="$APP_DIR/current"

# Init corre como root: todo lo que crea (release, vendor, logs de migrate...) es
# root y el app (usuario app) no podria escribirlo. Se llama desde el trap EXIT
# y no al final del init, para que un init fallido a medias tampoco deje
# ficheros root en los volumenes. chown -R no sigue symlinks: el storage del
# release (enlace) no se recorre dos veces y los releases viejos no se tocan.
fix_perms() {
  [ -n "${REL:-}" ] && [ -d "$REL" ] && chown -R app:app "$REL"
  [ -d "$APP_DIR/storage" ] && chown -R app:app "$APP_DIR/storage"
  chown -R app:app "$DATA_DIR"
  [ -L "$CUR" ] && chown -h app:app "$CUR"
  return 0
}

# Salida del init: limpia FETCH_HEAD (apunta a la URL con el PAT) y, si el
# despliegue fallo antes del swap, borra el release a medias. current no se ha
# movido, asi que la app sigue sirviendo la version anterior sin interrupcion.
on_init_exit() {
  local rc=$?
  rm -f "$REL/.git/FETCH_HEAD"
  if [ "$rc" -ne 0 ] && [ "${SWAPPED:-0}" != "1" ]; then
    echo "==> init fallo (rc=$rc): descartando el release, current no cambia" >&2
    cd / && rm -rf "$REL"
  fi
  fix_perms || true
}

# FrankenPHP resuelve el symlink de current UNA vez, al arrancar, y se queda con
# ese release: tras un swap sigue sirviendo el viejo y, cuando la poda lo borra,
# responde "No input file specified" hasta reiniciar (php/frankenphp#2266;
# resolve_root_symlink false no lo evita). Un reload --force de Caddy lo
# vuelve a resolver sin cortar peticiones. El init corre en otro contenedor y no
# puede hacerlo: app vigila current y se recarga a si mismo.
# Imprime el release que debe recordar el bucle: el nuevo si la recarga fue bien,
# el anterior si fallo (se reintenta en la siguiente vuelta).
reload_if_current_changed() {
  local last="$1" now
  now="$(readlink -f "$CUR" 2>/dev/null)" || now=""
  if [ -n "$now" ] && [ "$now" != "$last" ]; then
    echo "==> current cambio a $(basename "$now"): recargando FrankenPHP" >&2
    if frankenphp reload --force --address "$CADDY_ADMIN" \
         --config /etc/frankenphp/Caddyfile --adapter caddyfile >&2; then
      echo "$now"; return 0
    fi
  fi
  echo "$last"
}

watch_current() {
  local last
  last="$(readlink -f "$CUR" 2>/dev/null)" || last=""
  while sleep "${RELOAD_POLL:-3}"; do
    last="$(reload_if_current_changed "$last")"
  done
}

# Deja los N releases mas recientes (por nombre, 3 por defecto) y nunca borra el activo.
prune_releases() {
  local keep="${1:-3}" n=0 d id cur_id
  cur_id="$(basename "$(readlink -f "$CUR")")"
  for d in $(printf '%s\n' "$APP_DIR"/releases/*/ | sort -r); do
    [ -d "$d" ] || continue
    n=$((n + 1))
    id="$(basename "$d")"
    [ "$n" -le "$keep" ] && continue
    [ "$id" = "$cur_id" ] && continue
    rm -rf "$d"
  done
}

BIN_DIR="${BIN_DIR:-/opt/bin}"

# EXTRA_TOOLS="nombre|https://url|sha256,otro|https://url|sha256": binarios
# sueltos en el volumen app_bin, que app, queue y schedule montan :ro. Los
# instala root y siguen siendo de root: ni el proceso web ni yt-dlp -U pueden
# sustituirlos. Sin sha256 verificado no se instala nada.
install_tool() {
  local name="$1" url="$2" sha="$3" tmp
  # Marca por herramienta: sin cambio de hash no se vuelve a descargar.
  [ "$(cat "$BIN_DIR/.$name.sha256" 2>/dev/null)" = "$sha" ] && return 0
  echo "==> instalando $name"
  tmp="$(mktemp)"
  curl -fsSL --proto '=https' --tlsv1.2 -o "$tmp" "$url"
  if [ "$(sha256sum "$tmp" | cut -d' ' -f1)" != "$sha" ]; then
    echo "ERROR: sha256 de $name no coincide ($url)" >&2
    rm -f "$tmp"; return 1
  fi
  install -m 755 "$tmp" "$BIN_DIR/$name.new"
  rm -f "$tmp"
  mv -f "$BIN_DIR/$name.new" "$BIN_DIR/$name"
  printf '%s\n' "$sha" > "$BIN_DIR/.$name.sha256"
}

# YTDLP_VERSION (tag o latest) instala yt-dlp; el hash sale del SHA2-256SUMS de
# ese release. Cambiar la variable y redesplegar actualiza sin rebuild.
install_tools() {
  [ -n "${EXTRA_TOOLS:-}${YTDLP_VERSION:-}" ] || return 0
  mkdir -p "$BIN_DIR"
  local t name url sha base asset=yt-dlp_linux
  if [ -n "${YTDLP_VERSION:-}" ]; then
    base="https://github.com/yt-dlp/yt-dlp/releases"
    if [ "$YTDLP_VERSION" = latest ]; then base="$base/latest/download"; else base="$base/download/$YTDLP_VERSION"; fi
    [ "$(uname -m)" = aarch64 ] && asset=yt-dlp_linux_aarch64
    sha="$(curl -fsSL --proto '=https' --tlsv1.2 "$base/SHA2-256SUMS" | awk -v a="$asset" '$2==a{print $1}')"
    [ -n "$sha" ] || { echo "ERROR: sin sha256 de yt-dlp en $base" >&2; return 1; }
    install_tool yt-dlp "$base/$asset" "$sha"
  fi
  for t in $(printf '%s' "$EXTRA_TOOLS" | tr ',' ' '); do
    IFS='|' read -r name url sha <<< "$t"
    case "$name" in ''|*[!A-Za-z0-9._-]*|.*) echo "ERROR: nombre invalido en EXTRA_TOOLS: $t" >&2; return 1 ;; esac
    case "$url" in https://*) ;; *) echo "ERROR: EXTRA_TOOLS solo admite https: $t" >&2; return 1 ;; esac
    case "$sha" in *[!0-9a-f]*|'') echo "ERROR: EXTRA_TOOLS exige sha256 hex: $t" >&2; return 1 ;; esac
    [ "${#sha}" = 64 ] || { echo "ERROR: sha256 de $name no tiene 64 caracteres" >&2; return 1; }
    install_tool "$name" "$url" "$sha"
  done
}

do_init() {
  validate_env

  mkdir -p "$APP_DIR/releases" "$DATA_DIR"
  # Un solo init a la vez: dos inits podrian podar o borrar el release del otro.
  exec 9>"$APP_DIR/.deploy.lock"
  flock -n 9 || { echo "ERROR: ya hay otro init en curso" >&2; return 1; }

  # El pid evita colision si dos despliegues caen en el mismo segundo; el orden
  # por nombre sigue siendo el cronologico.
  REL="$APP_DIR/releases/$(date +%Y%m%d%H%M%S)-$$"
  SWAPPED=0
  # Despues del flock: si fuera antes, un segundo init con el mismo REL borraria
  # el release del init en curso. FETCH_HEAD apunta a la URL con el PAT.
  trap on_init_exit EXIT

  # El .git lo deja chown como app y este init corre como root: git lo trata
  # como propietario ajeno y se niega. Global (no -c) porque tambien lo usa
  # composer, que ejecuta git en el release para detectar la version.
  git config --global safe.directory '*'

  local url branch clean PREV="" cur_id="" d
  url="$(repo_url "$GIT_REPO" "${GITHUB_PAT:-}")"
  branch="${GIT_BRANCH:-main}"
  clean="-fd"

  # Restos de un init matado (SIGKILL no pasa por el trap): cualquier release
  # mas nuevo que current, o todos si aun no hay current.
  if [ -d "$CUR" ]; then
    PREV="$(readlink -f "$CUR")"
    cur_id="$(basename "$PREV")"
  fi
  for d in "$APP_DIR"/releases/*/; do
    [ -d "$d" ] || continue
    if [ -z "$cur_id" ] || [[ "$(basename "$d")" > "$cur_id" ]]; then rm -rf "$d"; fi
  done

  # update parte de una copia del release activo (vendor, node_modules y public/build
  # incluidos: composer y npm son incrementales). fresh parte de cero.
  mkdir -p "$REL"
  if [ -n "$PREV" ] && [ "${REDEPLOY_STRATEGY:-update}" != "fresh" ]; then
    cp -a "$PREV/." "$REL/"
  fi
  # Sin barra final: es un symlink al storage compartido y un rm -rf ".../storage/"
  # borraria el volumen. Git no debe tocarlo; se vuelve a enlazar tras el reset.
  rm -rf "$REL/storage"

  # Se inicializa el repo en sitio y se trae solo el commit de la rama.
  # reset --hard (no pull) para no tener merges ni conflictos, y borra lo que
  # el repo elimino.
  echo "==> sincronizando ${GIT_REPO} (${branch}) en ${REL}"
  g() { git -C "$REL" "$@"; }
  [ -d "$REL/.git" ] || g init -q
  g fetch --depth 1 "$url" "$branch"
  g reset -q --hard FETCH_HEAD
  g clean -q $clean -e /storage -e /.assets-hash
  echo "==> commit $(g rev-parse --short HEAD)"

  rm -rf "$REL/storage"
  ln -s "$APP_DIR/storage" "$REL/storage"

  # BUILD_ASSETS=auto compara la huella de las fuentes con la del release activo
  # (cada release guarda la suya en .assets-hash, que solo se escribe tras un
  # build exitoso: un build fallido descarta el release y se reintenta). fresh
  # fuerza la recompilacion.
  marker="$REL/.assets-hash"
  new_hash="$(assets_hash "$REL")"
  assets_changed=true
  if [ "${BUILD_ASSETS:-true}" = "auto" ] && [ "${REDEPLOY_STRATEGY:-update}" != "fresh" ] \
     && [ -n "$PREV" ] && [ "$(cat "$PREV/.assets-hash" 2>/dev/null)" = "$new_hash" ]; then
    assets_changed=false
  fi

  mkdir -p "$APP_DIR"/storage/framework/{cache/data,sessions,views} \
           "$APP_DIR"/storage/logs "$APP_DIR"/storage/app/public \
           "$REL"/bootstrap/cache "$DATA_DIR"

  if [ "${DB_CONNECTION:-sqlite}" = "sqlite" ]; then
    touch "${DB_DATABASE:-$DATA_DIR/database.sqlite}"
  fi

  cd "$REL"

  # bootstrap/cache llega con config/rutas del release anterior (cp -a): composer
  # arrancaria la app con ellas en package:discover.
  rm -f bootstrap/cache/*.php

  # Da el token a Composer para dependencias privadas de GitHub declaradas en
  # el composer.json del proyecto. Con ${GITHUB_PAT:-} y el guard de no-vacio:
  # sin el, set -u mata el init en cuanto la variable no esta definida, y con
  # un PAT vacio escribiriamos una credencial vacia en el auth.json.
  if [ -n "${GITHUB_PAT:-}" ]; then
    composer config --global --auth github-oauth.github.com "$GITHUB_PAT"
  fi

  install_tools

  echo "==> composer (APP_ENV=${APP_ENV:-production})"
  if [ "${APP_ENV:-production}" = "production" ]; then
    composer install --no-dev --optimize-autoloader --no-interaction --prefer-dist
  else
    composer install --no-interaction
  fi

  if [ "${BUILD_ASSETS:-true}" = "true" ] || { [ "${BUILD_ASSETS:-true}" = "auto" ] && [ "$assets_changed" = "true" ]; }; then
    echo "==> compilando assets"
    # Credenciales para paquetes privados de GitHub Packages (@scope/x con
    # registry npm.pkg.github.com). Sin esto el install muere con 401.
    #
    # Va en $HOME/.npmrc (init corre como root, o sea /root) y NUNCA en el
    # release: /app es un volumen y ahi el token persistiria, que es justo
    # lo que el diseno prohibe. Con ">" y no ">>": si el contenedor init se
    # reutiliza no se acumulan lineas. npm, pnpm y yarn classic leen ~/.npmrc.
    if [ -n "${GITHUB_PAT:-}" ]; then
      printf '//npm.pkg.github.com/:_authToken=%s\n' "$GITHUB_PAT" > "${HOME:-/root}/.npmrc"
      # yarn 2+ (berry) ignora ~/.npmrc: su equivalente es ~/.yarnrc.yml. Va en
      # el HOME por el mismo motivo, nunca en el .yarnrc.yml del proyecto.
      printf 'npmRegistries:\n  "//npm.pkg.github.com":\n    npmAuthToken: "%s"\n' \
        "$GITHUB_PAT" > "${HOME:-/root}/.yarnrc.yml"
    fi

    # El gestor lo decide el lockfile del proyecto: un Laravel con pnpm o yarn
    # es tan valido como uno con npm, y la imagen dice servir para cualquiera.
    # Ojo con npm ci: exige package-lock.json y aborta sin el, y el esqueleto
    # oficial de laravel/laravel no lo comitea. Por eso el ultimo caso es
    # npm install y no npm ci.
    if [ -f pnpm-lock.yaml ]; then
      pnpm install --frozen-lockfile
      run="pnpm run"
    elif [ -f yarn.lock ]; then
      # yarn 2+ (berry, reconocible por .yarnrc.yml) renombro --frozen-lockfile
      # a --immutable; yarn classic solo entiende el viejo.
      if [ -f .yarnrc.yml ]; then
        yarn install --immutable
      else
        yarn install --frozen-lockfile
      fi
      run="yarn run"
    elif [ -f package-lock.json ]; then
      npm ci
      run="npm run"
    else
      npm install
      run="npm run"
    fi
    # Con SSR, build:ssr ya incluye el build del cliente (vite build && vite build --ssr).
    if grep -q '"build:ssr"' package.json; then
      $run build:ssr
    else
      $run build
    fi
    printf '%s\n' "$new_hash" > "$marker"
  fi

  # --force: el enlace copiado del release anterior apunta a una ruta absoluta
  # que dejaria de existir al podarlo.
  php artisan storage:link --force || true

  # Todo lo que puede fallar va ANTES del swap: un fallo descarta este release
  # y la app sigue con el activo. optimize no necesita BD, por eso va antes de
  # migrate: asi no se migra la BD para un release que luego se descarta.
  if [ "${APP_ENV:-production}" = "production" ]; then
    echo "==> cacheando configuracion"
    # optimize hace config:cache, route:cache, view:cache y ademas event:cache.
    php artisan optimize
  fi

  # Las migraciones corren mientras el release anterior sigue sirviendo: deben
  # ser compatibles hacia atras (expand/contract).
  if [ "${RUN_MIGRATIONS:-false}" = "true" ]; then
    echo "==> migraciones"
    php artisan migrate --force
  fi

  # Swap atomico: mv -T renombra el symlink sin pasar por un estado intermedio.
  ln -sfn "releases/$(basename "$REL")" "$APP_DIR/current.tmp"
  mv -T "$APP_DIR/current.tmp" "$CUR"
  SWAPPED=1
  echo "==> activo: $(basename "$REL")"

  # Los workers son procesos largos: sin esto siguen con el codigo viejo (al
  # salir, Docker los relanza y el entrypoint vuelve a resolver current).
  # schedule vuelve a entrar en current cada minuto.
  php artisan queue:restart || true
  if [ -f config/horizon.php ]; then
    php artisan horizon:terminate || true
  fi
  prune_releases 3 || true

  echo "==> init completado"
}

main() {
  case "${1:-}" in
    init)
      do_init
      ;;
    app)
      cd "$APP_DIR"
      # WEB_SERVER lo fija la imagen (frankenphp | apache). Los comandos
      # init/schedule/queue/horizon son identicos en ambas.
      if [ "${WEB_SERVER:-frankenphp}" = "apache" ]; then
        exec apache2-foreground
      fi
      # FrankenPHP sirve Laravel directamente, sin Octane, con el Caddyfile
      # que la imagen trae en /etc/frankenphp (no en /app: ahi lo borraria el
      # init). SERVER_NAME por defecto a :3000 para que cuadren el puerto
      # publicado del compose y el healthcheck; el Caddyfile trae auto_https
      # off: el TLS lo pone el proxy de delante.
      export SERVER_NAME="${SERVER_NAME:-:3000}"
      # Mismo limite de subida que PHP (K/M/G de PHP son binarios: 16M -> 16MiB).
      if [ -z "${CADDY_MAX_SIZE:-}" ]; then
        case "${PHP_POST_MAX_SIZE:-16M}" in
          *[KkMmGg]) CADDY_MAX_SIZE="${PHP_POST_MAX_SIZE:-16M}iB" ;;
          *)         CADDY_MAX_SIZE="${PHP_POST_MAX_SIZE}" ;;
        esac
        export CADDY_MAX_SIZE
      fi
      # Admin por socket unix (lo usa watch_current); CADDY_ADMIN=off desactiva la
      # recarga automatica y entonces hay que reiniciar app tras cada despliegue.
      export CADDY_ADMIN="${CADDY_ADMIN:-unix//tmp/caddy-admin.sock}"
      if [ "$CADDY_ADMIN" != off ]; then watch_current & fi
      exec frankenphp run --config /etc/frankenphp/Caddyfile
      ;;
    schedule)
      # schedule:work no sirve con releases: lanza schedule:run desde el
      # base_path del release que arranco, que se queda viejo (y se poda). Aqui
      # cada minuto entra en current, y el ultimo schedule:run en segundo plano
      # se espera antes de salir.
      while :; do
        (cd "$CUR" && exec php artisan schedule:run) &
        sleep $((60 - 10#$(date +%S))) || break
      done
      wait
      ;;
    horizon)
      cd "$CUR"
      exec php artisan horizon
      ;;
    queue)
      cd "$CUR"
      exec php artisan queue:work ${QUEUE_OPTS:---tries=3 --timeout=90}
      ;;
    *)
      exec "$@"
      ;;
  esac
}

if [ "${ENTRYPOINT_SOURCED:-}" != "1" ]; then
  main "$@"
fi
