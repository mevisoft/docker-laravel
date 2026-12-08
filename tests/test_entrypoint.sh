#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."

FAILED=0
assert_eq() {
  if [ "$2" = "$3" ]; then
    echo "  ok: $1"
  else
    echo "  FAIL: $1"
    echo "    esperado: [$2]"
    echo "    obtenido: [$3]"
    FAILED=1
  fi
}

# entrypoint.sh trae set -euo pipefail; al sourcearlo heredamos -e y
# cualquier grep que devuelva 1 a proposito abortaria la suite.
ENTRYPOINT_SOURCED=1 . ./entrypoint.sh
set +e

echo "repo_url:"
assert_eq "owner/repo publico" \
  "https://github.com/acme/shop.git" \
  "$(repo_url acme/shop)"
assert_eq "owner/repo privado inyecta el PAT" \
  "https://x-access-token:ghp_xxx@github.com/acme/shop.git" \
  "$(repo_url acme/shop ghp_xxx)"
assert_eq "URL completa de github con PAT" \
  "https://x-access-token:ghp_xxx@github.com/acme/shop.git" \
  "$(repo_url https://github.com/acme/shop.git ghp_xxx)"
assert_eq "URL ssh se respeta tal cual" \
  "git@github.com:acme/shop.git" \
  "$(repo_url git@github.com:acme/shop.git ghp_xxx)"
assert_eq "host no-github se respeta tal cual" \
  "https://gitlab.com/acme/shop.git" \
  "$(repo_url https://gitlab.com/acme/shop.git)"

echo "validate_env:"
( GIT_REPO="" APP_KEY=base64:x validate_env ) 2>/dev/null
assert_eq "sin GIT_REPO falla" "1" "$?"
( GIT_REPO=acme/shop APP_KEY="" validate_env ) 2>/dev/null
assert_eq "sin APP_KEY falla" "1" "$?"
( GIT_REPO=acme/shop APP_KEY=base64:x validate_env ) 2>/dev/null
assert_eq "con ambas pasa" "0" "$?"

echo "init (produccion, fresh):"
WORK="$(mktemp -d)"
export STUB_LOG="$WORK/log"
# HOME aislado: el init escribe ~/.npmrc y ~/.yarnrc.yml (y ahora los sobrescribe).
export HOME="$WORK/home"; mkdir -p "$HOME"
: > "$STUB_LOG"
# El stub de git deja el contenido de STUB_REPO en el release, como un reset real.
mkdir -p "$WORK/repo"
echo '{}' > "$WORK/repo/package-lock.json"
env PATH="$PWD/tests/stubs:$PATH" STUB_REPO="$WORK/repo" \
    APP_DIR="$WORK/app" DATA_DIR="$WORK/data" \
    GIT_REPO=acme/shop GIT_BRANCH=main GITHUB_PAT=ghp_xxx \
    APP_KEY=base64:x APP_ENV=production \
    REDEPLOY_STRATEGY=fresh BUILD_ASSETS=true RUN_MIGRATIONS=true \
    DB_CONNECTION=sqlite DB_DATABASE="$WORK/data/database.sqlite" \
    ./entrypoint.sh init >/dev/null 2>&1
assert_eq "init termina bien" "0" "$?"

LOG="$(cat "$STUB_LOG")"
grep -q -- "fetch --depth 1 .* main" <<< "$LOG"
assert_eq "clona la rama configurada" "0" "$?"
grep -q "x-access-token:ghp_xxx" <<< "$LOG"
assert_eq "el clone usa el PAT" "0" "$?"
grep -q -- "clean -q -fd -e /storage -e /.assets-hash" <<< "$LOG"
assert_eq "limpia lo eliminado del repo sin tocar storage ni la marca de assets" "0" "$?"
grep -q -- "-fdx" <<< "$LOG"
assert_eq "ya no hace falta clean -fdx: fresh parte de un release vacio" "1" "$?"
grep -q -- "reset -q --hard FETCH_HEAD" <<< "$LOG"
assert_eq "sincroniza con reset --hard, no con pull" "0" "$?"
grep -qF -- "config --global safe.directory *" <<< "$LOG"
assert_eq "git acepta el .git que pertenece a app" "0" "$?"
grep -q "rsync" <<< "$LOG"
assert_eq "ya no se usa rsync" "1" "$?"
grep -q -- "composer install --no-dev" <<< "$LOG"
assert_eq "produccion instala sin dev" "0" "$?"
grep -q "npm run build" <<< "$LOG"
assert_eq "compila los assets" "0" "$?"
grep -q "npm ci" <<< "$LOG"
assert_eq "con package-lock.json usa npm ci" "0" "$?"
grep -q "migrate --force" <<< "$LOG"
assert_eq "corre migraciones" "0" "$?"
grep -q "artisan optimize" <<< "$LOG"
assert_eq "produccion cachea con optimize" "0" "$?"
assert_eq "crea storage/framework/views" "0" \
  "$([ -d "$WORK/app/storage/framework/views" ] && echo 0 || echo 1)"
assert_eq "crea el archivo sqlite" "0" \
  "$([ -f "$WORK/data/database.sqlite" ] && echo 0 || echo 1)"
assert_eq "el PAT no queda en app" "" \
  "$(grep -rl ghp_xxx "$WORK/app" 2>/dev/null)"
LINK="$(readlink "$WORK/app/current")"
case "$LINK" in releases/*) R=0 ;; *) R=1 ;; esac
assert_eq "current apunta a un release" "0" "$R"
assert_eq "el release activo existe y trae el codigo" "0" \
  "$([ -f "$WORK/app/$LINK/package-lock.json" ] && echo 0 || echo 1)"
assert_eq "storage del release es un symlink al volumen compartido" "$WORK/app/storage" \
  "$(readlink "$WORK/app/current/storage")"
grep "^chown" <<< "$LOG" | grep -q -- "-R app:app $WORK/app/$LINK"
assert_eq "chown devuelve el release nuevo al usuario app" "0" "$?"
grep -q "artisan down" <<< "$LOG"
assert_eq "no pone la app en mantenimiento" "1" "$?"
grep -q "storage:link --force" <<< "$LOG"
assert_eq "storage:link --force (el enlace copiado se rompe al podar)" "0" "$?"
L_OPT="$(grep -n "artisan optimize" "$STUB_LOG" | head -1 | cut -d: -f1)"
L_MIG="$(grep -n "migrate --force" "$STUB_LOG" | head -1 | cut -d: -f1)"
assert_eq "optimize corre antes que migrate" "0" "$([ "$L_OPT" -lt "$L_MIG" ] && echo 0 || echo 1)"
echo "init (sin GITHUB_PAT definida, repo publico):"
: > "$STUB_LOG"
env PATH="$PWD/tests/stubs:$PATH" \
    APP_DIR="$WORK/app-nopat" DATA_DIR="$WORK/data-nopat" \
    GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=production \
    BUILD_ASSETS=false RUN_MIGRATIONS=false \
    ./entrypoint.sh init >/dev/null 2>&1
assert_eq "init no muere por set -u sin GITHUB_PAT" "0" "$?"
grep -q "composer config --global --auth" "$STUB_LOG"
assert_eq "sin PAT no escribe credencial vacia en el auth.json" "1" "$?"

echo "init (sin package-lock.json):"
: > "$STUB_LOG"
env PATH="$PWD/tests/stubs:$PATH" \
    APP_DIR="$WORK/app-nolock" DATA_DIR="$WORK/data-nolock" \
    GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=production \
    BUILD_ASSETS=true RUN_MIGRATIONS=false \
    ./entrypoint.sh init >/dev/null 2>&1
LOG="$(cat "$STUB_LOG")"
grep -q "npm install" <<< "$LOG"
assert_eq "sin package-lock.json usa npm install" "0" "$?"
grep -q "npm ci" <<< "$LOG"
assert_eq "sin package-lock.json no usa npm ci" "1" "$?"

echo "init (credenciales de GitHub Packages para el gestor de assets):"
: > "$STUB_LOG"
NPMHOME="$WORK/npmhome"
mkdir -p "$NPMHOME" "$WORK/app-npmrc"
env PATH="$PWD/tests/stubs:$PATH" HOME="$NPMHOME" \
    APP_DIR="$WORK/app-npmrc" DATA_DIR="$WORK/data-npmrc" \
    GIT_REPO=acme/shop GITHUB_PAT=ghp_secreto APP_KEY=base64:x APP_ENV=production \
    BUILD_ASSETS=true RUN_MIGRATIONS=false \
    ./entrypoint.sh init >/dev/null 2>&1
grep -q "//npm.pkg.github.com/:_authToken=ghp_secreto" "$NPMHOME/.npmrc" 2>/dev/null
assert_eq "el PAT llega al .npmrc del HOME para paquetes privados" "0" "$?"
grep -q "npmAuthToken: \"ghp_secreto\"" "$NPMHOME/.yarnrc.yml" 2>/dev/null
assert_eq "el PAT llega tambien al .yarnrc.yml (yarn 2+ ignora .npmrc)" "0" "$?"
assert_eq "el PAT NO acaba en el volumen de la app" "" \
  "$(grep -rl ghp_secreto "$WORK/app-npmrc" 2>/dev/null)"

: > "$STUB_LOG"
NPMHOME2="$WORK/npmhome2"
mkdir -p "$NPMHOME2" "$WORK/app-nonpmrc"
env PATH="$PWD/tests/stubs:$PATH" HOME="$NPMHOME2" \
    APP_DIR="$WORK/app-nonpmrc" DATA_DIR="$WORK/data-nonpmrc" \
    GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=production \
    BUILD_ASSETS=true RUN_MIGRATIONS=false \
    ./entrypoint.sh init >/dev/null 2>&1
assert_eq "sin PAT no escribe .npmrc" "1" \
  "$([ -f "$NPMHOME2/.npmrc" ] && echo 0 || echo 1)"
assert_eq "sin PAT no escribe .yarnrc.yml" "1" \
  "$([ -f "$NPMHOME2/.yarnrc.yml" ] && echo 0 || echo 1)"

echo "init (gestor de paquetes segun el lockfile):"
for caso in "pnpm-lock.yaml|pnpm install --frozen-lockfile|pnpm run build" \
            "yarn.lock|yarn install --frozen-lockfile|yarn run build" \
            "package-lock.json|npm ci|npm run build"; do
  lock="${caso%%|*}"; resto="${caso#*|}"; inst="${resto%%|*}"; build="${resto##*|}"
  dir="$WORK/pm-${lock%%.*}"
  : > "$STUB_LOG"
  mkdir -p "$dir-repo" && touch "$dir-repo/$lock"
  env PATH="$PWD/tests/stubs:$PATH" STUB_REPO="$dir-repo" \
      APP_DIR="$dir" DATA_DIR="$WORK/pm-data" \
      GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=production \
      BUILD_ASSETS=true RUN_MIGRATIONS=false \
      ./entrypoint.sh init >/dev/null 2>&1
  LOG="$(cat "$STUB_LOG")"
  grep -qx "$inst" <<< "$LOG"
  assert_eq "con $lock instala con: $inst" "0" "$?"
  grep -qx "$build" <<< "$LOG"
  assert_eq "con $lock compila con: $build" "0" "$?"
done
: > "$STUB_LOG"
mkdir -p "$WORK/pm-berry-repo" && touch "$WORK/pm-berry-repo/yarn.lock" "$WORK/pm-berry-repo/.yarnrc.yml"
env PATH="$PWD/tests/stubs:$PATH" STUB_REPO="$WORK/pm-berry-repo" \
    APP_DIR="$WORK/pm-berry" DATA_DIR="$WORK/pm-data" \
    GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=production \
    BUILD_ASSETS=true RUN_MIGRATIONS=false \
    ./entrypoint.sh init >/dev/null 2>&1
grep -qx "yarn install --immutable" "$STUB_LOG"
assert_eq "yarn berry (.yarnrc.yml) usa --immutable, no --frozen-lockfile" "0" "$?"

echo "init (local, update):"
: > "$STUB_LOG"
env PATH="$PWD/tests/stubs:$PATH" \
    APP_DIR="$WORK/app2" DATA_DIR="$WORK/data2" \
    GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=local \
    REDEPLOY_STRATEGY=update BUILD_ASSETS=false RUN_MIGRATIONS=false \
    ./entrypoint.sh init >/dev/null 2>&1
LOG="$(cat "$STUB_LOG")"
grep -q -- "clean -q -fd -e /storage -e /.assets-hash" <<< "$LOG"
assert_eq "update borra lo eliminado pero conserva lo ignorado (vendor)" "0" "$?"
grep -q "npm run build" <<< "$LOG"
assert_eq "no compila si BUILD_ASSETS=false" "1" "$?"
grep -q "artisan optimize" <<< "$LOG"
assert_eq "local no cachea" "1" "$?"

echo "init (BUILD_ASSETS=auto, marca de build por release):"
AUTO="$(mktemp -d)"
run_auto() {
  : > "$STUB_LOG"
  env PATH="$PWD/tests/stubs:$PATH" APP_DIR="$AUTO/app" DATA_DIR="$AUTO/data" \
      GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=local BUILD_ASSETS=auto \
      ./entrypoint.sh init >/dev/null 2>&1
}
# el stub de git no crea repo, asi que la huella de las fuentes es la del vacio.
# Release activo sembrado a mano: la marca vive en su propio release.
mkdir -p "$AUTO/app/releases/00000000000000-seed"
echo "4294967295 0" > "$AUTO/app/releases/00000000000000-seed/.assets-hash"
ln -s releases/00000000000000-seed "$AUTO/app/current"
run_auto
grep -q "npm install" "$STUB_LOG"
assert_eq "auto salta el build si la marca del release activo coincide" "1" "$?"
assert_eq "el release nuevo hereda la marca" "4294967295 0" "$(cat "$AUTO/app/current/.assets-hash")"
rm -f "$AUTO/app/current/.assets-hash"
run_auto
grep -q "npm install" "$STUB_LOG"
assert_eq "auto compila si no hay marca" "0" "$?"
assert_eq "tras compilar guarda la marca en el release nuevo" "4294967295 0" "$(cat "$AUTO/app/current/.assets-hash")"
echo "otra huella" > "$AUTO/app/current/.assets-hash"
run_auto
grep -q "npm install" "$STUB_LOG"
assert_eq "auto compila si la marca no coincide" "0" "$?"
echo "4294967295 0" > "$AUTO/app/current/.assets-hash"
: > "$STUB_LOG"
env PATH="$PWD/tests/stubs:$PATH" APP_DIR="$AUTO/app" DATA_DIR="$AUTO/data" \
    GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=local BUILD_ASSETS=auto REDEPLOY_STRATEGY=fresh \
    ./entrypoint.sh init >/dev/null 2>&1
grep -q "npm install" "$STUB_LOG"
assert_eq "fresh fuerza la recompilacion aunque la marca coincida" "0" "$?"

echo "init (falla a medias: el release se descarta y current no cambia):"
FAILC="$(mktemp -d)"
printf '#!/usr/bin/env bash\nexit 1\n' > "$FAILC/composer"; chmod +x "$FAILC/composer"
mkdir -p "$FAILC/app/releases/00000000000000-old"
touch "$FAILC/app/releases/00000000000000-old/artisan"
ln -s releases/00000000000000-old "$FAILC/app/current"
: > "$STUB_LOG"
env PATH="$FAILC:$PWD/tests/stubs:$PATH" APP_DIR="$FAILC/app" DATA_DIR="$FAILC/data" \
    GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=local BUILD_ASSETS=false \
    ./entrypoint.sh init >/dev/null 2>&1
assert_eq "init falla si composer falla" "1" "$?"
assert_eq "current sigue apuntando al release anterior" "releases/00000000000000-old" \
  "$(readlink "$FAILC/app/current")"
assert_eq "el release a medias se borra" "1" "$(ls "$FAILC/app/releases" | wc -l | tr -d ' ')"
grep "^chown" "$STUB_LOG" | grep -q -- "$FAILC/data"
assert_eq "chown corre aunque el init falle" "0" "$?"
grep -q "artisan down\|artisan up" "$STUB_LOG"
assert_eq "no toca el modo mantenimiento" "1" "$?"

echo "init (restos de un init matado):"
LEFT="$(mktemp -d)"
mkdir -p "$LEFT/app/releases/20200101000000-old" "$LEFT/app/releases/99999999999999-leftover"
ln -s releases/20200101000000-old "$LEFT/app/current"
env PATH="$PWD/tests/stubs:$PATH" APP_DIR="$LEFT/app" DATA_DIR="$LEFT/data" \
    GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=local BUILD_ASSETS=false \
    ./entrypoint.sh init >/dev/null 2>&1
assert_eq "borra releases mas nuevos que current (restos)" "1" \
  "$([ -d "$LEFT/app/releases/99999999999999-leftover" ] && echo 0 || echo 1)"
assert_eq "conserva el release activo anterior" "0" \
  "$([ -d "$LEFT/app/releases/20200101000000-old" ] && echo 0 || echo 1)"

echo "init (poda: conserva los 3 ultimos):"
PRUNE="$(mktemp -d)"
for i in 1 2 3 4 5; do
  env PATH="$PWD/tests/stubs:$PATH" APP_DIR="$PRUNE/app" DATA_DIR="$PRUNE/data" \
      GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=local BUILD_ASSETS=false \
      ./entrypoint.sh init >/dev/null 2>&1
done
assert_eq "tras 5 despliegues quedan 3 releases" "3" "$(ls "$PRUNE/app/releases" | wc -l | tr -d ' ')"
assert_eq "el activo sobrevive a la poda" "0" \
  "$([ -d "$PRUNE/app/$(readlink "$PRUNE/app/current")" ] && echo 0 || echo 1)"

echo "init (git fetch falla, no debe dejar el PAT en el volumen):"
: > "$STUB_LOG"
env PATH="$PWD/tests/stubs-failgit:$PWD/tests/stubs:$PATH" \
    APP_DIR="$WORK/app3" DATA_DIR="$WORK/data3" \
    GIT_REPO=acme/shop GIT_BRANCH=main GITHUB_PAT=ghp_xxx \
    APP_KEY=base64:x \
    ./entrypoint.sh init >/dev/null 2>&1
assert_eq "init termina mal si git fetch falla" "1" "$?"
assert_eq "el PAT no queda en .git" "" \
  "$(grep -rl ghp_xxx "$WORK/app3" 2>/dev/null)"

echo "init (EXTRA_TOOLS):"
SRV="$(mktemp -d)"
printf '#!/bin/sh\necho 1.0\n' > "$SRV/mytool"
SHA="$(sha256sum "$SRV/mytool" | cut -d' ' -f1)"
run_tools() {  # BIN_DIR en $1; el resto, variables extra
  local bin="$1"; shift
  : > "$STUB_LOG"
  env PATH="$PWD/tests/stubs:$PATH" STUB_CURL_DIR="$SRV" BIN_DIR="$bin" \
      APP_DIR="$WORK/tools-app" DATA_DIR="$WORK/tools-data" \
      GIT_REPO=acme/shop APP_KEY=base64:x APP_ENV=local BUILD_ASSETS=false "$@" \
      ./entrypoint.sh init >/dev/null 2>&1
}
run_tools "$WORK/b2" "EXTRA_TOOLS=mytool|https://x.test/mytool|$SHA"
assert_eq "sha256 correcto instala" "0" "$?"
assert_eq "deja el binario ejecutable" "0" "$([ -x "$WORK/b2/mytool" ] && echo 0 || echo 1)"
run_tools "$WORK/b2" "EXTRA_TOOLS=mytool|https://x.test/mytool|$SHA"
grep -q "^curl .*-o" "$STUB_LOG"
assert_eq "sin cambio de hash no vuelve a descargar" "1" "$?"
run_tools "$WORK/b3" "EXTRA_TOOLS=mytool|https://x.test/mytool|$(printf '0%.0s' {1..64})"
assert_eq "sha256 que no coincide aborta el init" "1" "$?"
assert_eq "sha256 incorrecto no instala nada" "1" "$([ -e "$WORK/b3/mytool" ] && echo 0 || echo 1)"
run_tools "$WORK/b4" "EXTRA_TOOLS=mytool|https://x.test/mytool|"
assert_eq "sin sha256 aborta" "1" "$?"
run_tools "$WORK/b5" "EXTRA_TOOLS=mytool|http://x.test/mytool|$SHA"
assert_eq "rechaza http" "1" "$?"
run_tools "$WORK/b6" "EXTRA_TOOLS=../mytool|https://x.test/mytool|$SHA"
assert_eq "rechaza nombres con ruta" "1" "$?"
cp "$SRV/mytool" "$SRV/yt-dlp_linux"
echo "$SHA  yt-dlp_linux" > "$SRV/SHA2-256SUMS"
run_tools "$WORK/b9" YTDLP_VERSION=2026.01.01
assert_eq "YTDLP_VERSION instala yt-dlp" "0" "$([ -x "$WORK/b9/yt-dlp" ] && echo 0 || echo 1)"
grep -q "download/2026.01.01/yt-dlp_linux" "$STUB_LOG"
assert_eq "YTDLP_VERSION descarga ese tag" "0" "$?"
echo "0000  yt-dlp_linux" > "$SRV/SHA2-256SUMS"
run_tools "$WORK/b10" YTDLP_VERSION=latest
assert_eq "hash del SUMS que no coincide aborta" "1" "$?"
run_tools "$WORK/b8"
assert_eq "sin EXTRA_TOOLS no crea el directorio" "1" "$([ -d "$WORK/b8" ] && echo 0 || echo 1)"

echo "recarga de FrankenPHP cuando current cambia (php/frankenphp#2266):"
RL="$(mktemp -d)"
mkdir -p "$RL/releases/A" "$RL/releases/B"
ln -s releases/A "$RL/current"
RA="$(readlink -f "$RL/current")"; RB="$(readlink -f "$RL/releases/B")"
: > "$STUB_LOG"
( CUR="$RL/current"; CADDY_ADMIN="unix//tmp/x.sock"; PATH="$PWD/tests/stubs:$PATH"
  reload_if_current_changed "$RA" 2>/dev/null > "$RL/r1"
  ln -sfn releases/B "$CUR"
  reload_if_current_changed "$RA" 2>/dev/null > "$RL/r2" )
assert_eq "sin cambio de current no recarga" "$RA" "$(cat "$RL/r1")"
assert_eq "recarga una sola vez, con --force y el socket admin" "1" \
  "$(grep -c -- "^frankenphp reload --force --address unix//tmp/x.sock --config /etc/frankenphp/Caddyfile --adapter caddyfile" "$STUB_LOG")"
assert_eq "tras recargar recuerda el release nuevo" "$RB" "$(cat "$RL/r2")"
FAILR="$(mktemp -d)"; printf '#!/usr/bin/env bash\nexit 1\n' > "$FAILR/frankenphp"; chmod +x "$FAILR/frankenphp"
( CUR="$RL/current"; CADDY_ADMIN="unix//tmp/x.sock"; PATH="$FAILR:$PATH"
  reload_if_current_changed "$RA" 2>/dev/null > "$RL/r3" )
assert_eq "si la recarga falla conserva el release anterior (reintenta luego)" "$RA" "$(cat "$RL/r3")"

echo "dispatch de roles:"
: > "$STUB_LOG"
env PATH="$PWD/tests/stubs:$PATH" APP_DIR="$WORK/app" \
    ./entrypoint.sh app >/dev/null 2>&1
grep -qx "frankenphp run --config /etc/frankenphp/Caddyfile" "$STUB_LOG"
assert_eq "el rol app sirve con frankenphp y el Caddyfile de la imagen" "0" "$?"
grep -qx "SERVER_NAME=:3000" "$STUB_LOG"
assert_eq "el rol app exporta SERVER_NAME=:3000 por defecto" "0" "$?"
grep -qi "octane" "$STUB_LOG"
assert_eq "el rol app no arranca octane" "1" "$?"
: > "$STUB_LOG"
env PATH="$PWD/tests/stubs:$PATH" APP_DIR="$WORK/app" \
    ./entrypoint.sh app >/dev/null 2>&1
env PATH="$PWD/tests/stubs:$PATH" APP_DIR="$WORK/app" SERVER_NAME=":9999" \
    ./entrypoint.sh app >/dev/null 2>&1
grep -qx "SERVER_NAME=:9999" "$STUB_LOG"
assert_eq "un SERVER_NAME del .env manda sobre el default" "0" "$?"

# current existe desde el primer init (APP_DIR=$WORK/app). El stub de sleep corta
# el bucle de schedule tras la primera vuelta.
for caso in "schedule|php artisan schedule:run" "queue|php artisan queue:work --tries=3"; do
  role="${caso%%|*}"; esperado="${caso#*|}"
  : > "$STUB_LOG"
  env PATH="$PWD/tests/stubs:$PATH" APP_DIR="$WORK/app" \
      QUEUE_OPTS="--tries=3" \
      ./entrypoint.sh "$role" >/dev/null 2>&1
  grep -qx "$esperado" "$STUB_LOG"
  assert_eq "el rol $role lanza: $esperado" "0" "$?"
done
grep -q "schedule:work" "$STUB_LOG"
assert_eq "schedule ya no usa schedule:work (se quedaria en el release viejo)" "1" "$?"
: > "$STUB_LOG"
env PATH="$PWD/tests/stubs:$PATH" ./entrypoint.sh php -v >/dev/null 2>&1
assert_eq "comando libre se ejecuta tal cual" "php -v" "$(cat "$STUB_LOG")"

rm -rf "$WORK"

exit $FAILED
