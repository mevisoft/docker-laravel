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

# El servidor tiene que servir, con PHP, el release al que apunta current. Un
# archivo estatico no vale: FrankenPHP seguia sirviendo el release viejo (y daba
# "No input file specified" al podarlo) aunque Caddy ya viera current nuevo.
# El script devuelve el nombre del release que lo ejecuta (__DIR__ ya va resuelto).
serves_current_release() {
  local want got i
  want="$($C exec -T app sh -c 'basename "$(readlink -f /app/current)"')"
  $C exec -T app sh -c "echo '<?php echo basename(dirname(__DIR__));' > /app/current/public/__rel.php"
  for i in $(seq 1 20); do
    got="$(curl -s "http://localhost:$PORT/__rel.php" || true)"
    [ "$got" = "$want" ] && return 0
    sleep 1
  done
  echo "FAIL: PHP sirve '$got' pero current es '$want'" >&2
  return 1
}

serves_current_release || exit 1
echo "==> release activo: $($C exec -T app readlink /app/current)"

# 5 despliegues: a partir del 4.o la poda borra el primer release, que es el
# que FrankenPHP tenia fijado. /up debe dar 200 SIEMPRE, tambien durante el
# reload posterior al swap (10 s extra tras terminar el init).
for n in 2 3 4 5; do
  echo "==> despliegue $n: /up debe responder 200 SIEMPRE"
  PREV="$($C exec -T app readlink /app/current)"
  EXTRA=""; [ "$n" -gt 2 ] && EXTRA="-e BUILD_ASSETS=false"
  BAD=0; TOTAL=0
  ( $C run --rm -T $EXTRA init init >/dev/null 2>&1; echo $? > "$ENVF.rc" ) &
  INIT_PID=$!
  while kill -0 "$INIT_PID" 2>/dev/null; do
    code="$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:$PORT/up" || true)"
    TOTAL=$((TOTAL + 1)); [ "$code" = 200 ] || { BAD=$((BAD + 1)); echo "   respuesta $code" >&2; }
    sleep 0.5
  done
  wait "$INIT_PID" || true
  [ "$(cat "$ENVF.rc" 2>/dev/null)" = 0 ] || { echo "FAIL: el despliegue $n fallo" >&2; rm -f "$ENVF.rc"; exit 1; }
  rm -f "$ENVF.rc"
  for i in $(seq 1 20); do
    code="$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:$PORT/up" || true)"
    TOTAL=$((TOTAL + 1)); [ "$code" = 200 ] || { BAD=$((BAD + 1)); echo "   respuesta $code" >&2; }
    sleep 0.5
  done
  [ "$BAD" = 0 ] || { echo "FAIL: $BAD de $TOTAL peticiones a /up no dieron 200 (despliegue $n)" >&2; exit 1; }
  NOW="$($C exec -T app readlink /app/current)"
  [ "$PREV" != "$NOW" ] || { echo "FAIL: current no cambio en el despliegue $n" >&2; exit 1; }
  serves_current_release || exit 1
  echo "==> $TOTAL peticiones, todas 200; sirve $NOW ($($C exec -T app ls /app/releases | wc -l | tr -d ' ') releases)"
done

echo "==> la poda dejo 3 releases y el servidor sigue sirviendo"
[ "$($C exec -T app ls /app/releases | wc -l | tr -d ' ')" = 3 ] || { echo "FAIL: la poda no dejo 3 releases" >&2; exit 1; }
curl -fsS "http://localhost:$PORT/up" >/dev/null || { echo "FAIL: /up tras la poda" >&2; exit 1; }

echo "OK: smoke test superado ($VARIANT)"
