#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

ENVF=.env.smoke
PORT=8901
# SMOKE_REPO/SMOKE_BRANCH por defecto apuntan al esqueleto oficial de Laravel
# (sin package-lock.json, ejercita la rama npm install de entrypoint.sh).
# Para ejercitar la rama npm ci contra un proyecto real con lockfiles:
#   SMOKE_REPO=LaravelDaily/Laravel-13-Teams-Demo SMOKE_BRANCH=main ./smoke-test.sh
SMOKE_REPO="${SMOKE_REPO:-laravel/laravel}"
SMOKE_BRANCH="${SMOKE_BRANCH:-13.x}"

# VARIANT=apache ./smoke-test.sh prueba una; por defecto prueba las dos.
if [ -z "${VARIANT:-}" ]; then
  for v in frankenphp apache; do VARIANT="$v" "$0" || exit 1; done
  exit 0
fi
PROJECT="laravel-smoke-$VARIANT"

cleanup() {
  docker compose --env-file "$ENVF" -p "$PROJECT" down -v --remove-orphans >/dev/null 2>&1 || true
  rm -f "$ENVF"
}
trap cleanup EXIT

echo "==> construyendo imagen de prueba"
docker build --build-arg VARIANT="$VARIANT" -t "laravel-deploy:smoke-$VARIANT" .

cat > "$ENVF" <<EOF
ENV_FILE=$ENVF
IMAGE=laravel-deploy:smoke-$VARIANT
GIT_REPO=$SMOKE_REPO
GIT_BRANCH=$SMOKE_BRANCH
GITHUB_PAT=
REDEPLOY_STRATEGY=fresh
BUILD_ASSETS=true
RUN_MIGRATIONS=true
APP_PORT=$PORT
QUEUE_OPTS="--tries=1 --timeout=30"
APP_KEY=base64:$(openssl rand -base64 32)
APP_ENV=production
APP_DEBUG=false
APP_URL=http://localhost:$PORT
DB_CONNECTION=sqlite
DB_DATABASE=/data/database.sqlite
EOF

echo "==> levantando el stack"
docker compose --env-file "$ENVF" -p "$PROJECT" up -d

echo "==> esperando /up (max 180s)"
for i in $(seq 1 90); do
  if curl -fsS "http://localhost:$PORT/up" >/dev/null 2>&1; then
    echo "==> /up responde 200 tras $((i * 2))s aprox"
    break
  fi
  if [ "$i" = 90 ]; then
    echo "FAIL: /up nunca respondio" >&2
    docker compose --env-file "$ENVF" -p "$PROJECT" logs --tail=50 >&2
    exit 1
  fi
  sleep 2
done

echo "==> verificando servicios de fondo"
RUNNING="$(docker compose --env-file "$ENVF" -p "$PROJECT" ps --services --status running | sort | tr '\n' ' ')"
case "$RUNNING" in
  *app*) ;;
  *) echo "FAIL: app no esta running (running: $RUNNING)" >&2; exit 1 ;;
esac
case "$RUNNING" in
  *queue*) ;;
  *) echo "FAIL: queue no esta running (running: $RUNNING)" >&2; exit 1 ;;
esac
case "$RUNNING" in
  *schedule*) ;;
  *) echo "FAIL: schedule no esta running (running: $RUNNING)" >&2; exit 1 ;;
esac

echo "==> verificando que el PAT no quedo en el volumen (.git persiste, el token no)"
if docker compose --env-file "$ENVF" -p "$PROJECT" run --rm --no-deps -T app \
     sh -c 'grep -rq x-access-token /app/releases/*/.git'; then
  echo "FAIL: hay un token en /app/releases/*/.git" >&2
  exit 1
fi

C="docker compose --env-file $ENVF -p $PROJECT"
REL1="$($C exec -T app readlink /app/current)"
echo "==> release activo: $REL1"

echo "==> segundo despliegue (rama update): /up debe responder 200 SIEMPRE durante el init"
# Sin artisan down no puede haber ni un 503. Un bucle de curl cuenta las respuestas
# distintas de 200 mientras el init construye el release nuevo.
BAD=0; TOTAL=0
( $C run --rm -T init init >/dev/null 2>&1; echo $? > "$ENVF.rc" ) &
INIT_PID=$!
while kill -0 "$INIT_PID" 2>/dev/null; do
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:$PORT/up" || true)"
  TOTAL=$((TOTAL + 1))
  [ "$code" = 200 ] || { BAD=$((BAD + 1)); echo "   respuesta $code durante el despliegue" >&2; }
  sleep 0.5
done
wait "$INIT_PID" || true
[ "$(cat "$ENVF.rc" 2>/dev/null)" = 0 ] || { echo "FAIL: el segundo init fallo" >&2; rm -f "$ENVF.rc"; exit 1; }
rm -f "$ENVF.rc"
[ "$BAD" = 0 ] || { echo "FAIL: $BAD de $TOTAL peticiones a /up no dieron 200 durante el despliegue" >&2; exit 1; }
echo "==> $TOTAL peticiones durante el despliegue, todas 200"

REL2="$($C exec -T app readlink /app/current)"
[ "$REL1" != "$REL2" ] || { echo "FAIL: current no cambio tras el redeploy ($REL1)" >&2; exit 1; }

echo "==> el servidor sirve el release NUEVO (no el anterior)"
# Un fichero solo existe en el release nuevo: si el servidor siguiera en el viejo
# (p. ej. FrankenPHP resolviendo el symlink al arrancar), daria 404 aunque /up sea 200.
$C exec -T app sh -c "echo ok > /app/current/public/__release_check.txt"
[ "$(curl -s "http://localhost:$PORT/__release_check.txt")" = "ok" ] \
  || { echo "FAIL: el servidor no sirve /app/current tras el swap" >&2; exit 1; }
$C exec -T app rm -f /app/current/public/__release_check.txt

echo "OK: smoke test superado ($VARIANT)"
