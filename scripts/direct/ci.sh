#!/usr/bin/env bash
# CI directe (sans GitHub Actions) : rejoue sur un commit exact les contrôles bloquants du workflow « CI »
# (.github/workflows/ci.yml), sur la machine locale (Z620, dellstation, i3…). Décision d'Olivier du 30/11/2026 :
# GitHub Actions en dernier recours seulement ; la voie normale est la chaîne locale qui appelle ce script.
#
#   scripts/direct/ci.sh [<commit>] [--statut]
#
# <commit>  : défaut HEAD. Testé dans une copie propre (git worktree détaché dans un dossier temporaire).
# --statut  : publie le résultat sur le commit (statut GitHub « direct-ci », visible sur la PR).
#
# Jobs rejoués, dans cet ordre (mêmes commandes que le workflow ; À GARDER SYNCHRONES, contrôlé par
# scripts/direct/coherence_test.sh, lancé en premier) :
#   backend : gofmt, go vet, go test -race avec couverture (Postgres 18 et Redis 8 jetables) ;
#   web     : npm ci, npx nuxt typecheck, npm test, npm run build (Node 24) ;
#   engine  : python -m unittest discover -s tests -t . -v, python -m mammomesh_engine.materiel (Python 3.12) ;
#   e2e     : build du binaire Go, build Nuxt, Playwright (Postgres 18 jetable) ;
#   images  : scripts/init-secrets.sh, docker compose config --quiet, docker compose build api web,
#             docker build deploy/backup.
# Versions : Go exact de backend/go.mod (GOTOOLCHAIN, comme setup-go go-version-file) ; Node 24 = dernière 24.x
# officielle (comme setup-node « 24 »), téléchargée et vérifiée (SHASUMS256) dans le cache si absente ; Python 3.12 via
# uv. Écarts voulus (environnement seulement) : Postgres et Redis publiés sur PG_PORT / REDIS_PORT (défauts 55432 et
# 56379 : 5432 est souvent occupé sur les machines de la chaîne), URL de test adaptées ; Playwright installé sans
# --with-deps (pas de sudo) ; docker/setup-buildx-action et upload-artifact sans objet hors GitHub.
#
# Prérequis : git, Docker (compose, buildx), Go ≥ 1.21, gcc (go test -race), curl, uv (ou python3.12), openssl ;
# gh pour --statut. Journaux : ${DIRECT_LOG_DIR:-/tmp/ci-direct}/<commit court>/.
set -euo pipefail

COMMIT=HEAD
STATUT=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --statut) STATUT=1 ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    -*) echo "option inconnue : $1" >&2; exit 2 ;;
    *) COMMIT="$1" ;;
  esac
  shift
done

ROOT="$(git rev-parse --show-toplevel)"
cd "$ROOT"
GH_REPO="${GH_REPO:-olegrand1976/mammomesh}"
NODE_MAJEUR=24
PYTHON_VERSION=3.12
PG_IMAGE=postgres:18-alpine
REDIS_IMAGE=redis:8-alpine
PG_PORT="${PG_PORT:-55432}"
REDIS_PORT="${REDIS_PORT:-56379}"
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/ci-direct"
heure() { TZ=Europe/Brussels date +%H:%M:%S; }
etape() { echo "== $(heure) $*"; }

command -v go >/dev/null || for d in "$HOME"/.local/opt/go*/bin "$HOME"/.local/sdk/go*/bin; do [ -x "$d/go" ] && PATH="$d:$PATH" && break; done
command -v uv >/dev/null || { [ -x "$HOME/.local/bin/uv" ] && PATH="$HOME/.local/bin:$PATH"; }
export PATH
for outil in git docker go gcc curl openssl; do
  command -v "$outil" >/dev/null || { echo "outil manquant : $outil" >&2; exit 1; }
done
docker compose version >/dev/null 2>&1 || { echo "outil manquant : docker compose" >&2; exit 1; }
command -v uv >/dev/null || command -v "python${PYTHON_VERSION}" >/dev/null || { echo "outil manquant : uv ou python${PYTHON_VERSION}" >&2; exit 1; }
[ "$STATUT" = 0 ] || command -v gh >/dev/null || { echo "outil manquant : gh (--statut)" >&2; exit 1; }

# Node 24 : celui du PATH s'il est en 24.x, sinon la dernière 24.x officielle (setup-node « 24 ») dans le cache.
node_24() {
  local v base dir
  if node -v 2>/dev/null | grep -q "^v${NODE_MAJEUR}\."; then return 0; fi
  v="$(curl -fsSL https://nodejs.org/dist/index.json | python3 -I -c "import json,sys; print([r['version'] for r in json.load(sys.stdin) if r['version'].startswith('v${NODE_MAJEUR}.')][0])")"
  base="node-${v}-linux-x64"
  dir="$CACHE/$base"
  if [ ! -x "$dir/bin/node" ]; then
    mkdir -p "$CACHE"
    curl -fsSL -o "$CACHE/${base}.tar.xz" "https://nodejs.org/dist/${v}/${base}.tar.xz"
    curl -fsSL -o "$CACHE/SHASUMS256-${v}.txt" "https://nodejs.org/dist/${v}/SHASUMS256.txt"
    (cd "$CACHE" && grep " ${base}.tar.xz\$" "SHASUMS256-${v}.txt" | sha256sum -c - >/dev/null)
    tar -xJf "$CACHE/${base}.tar.xz" -C "$CACHE"
    rm -f "$CACHE/${base}.tar.xz"
  fi
  PATH="$dir/bin:$PATH"
}
node_24
export PATH
node -v | grep -q "^v${NODE_MAJEUR}\." || { echo "Node ${NODE_MAJEUR} attendu (comme la CI), trouvé $(node -v)" >&2; exit 1; }

git fetch -q origin 2>/dev/null || echo "AVERTISSEMENT : fetch d'origin impossible, références locales utilisées"
SHA="$(git rev-parse --verify "${COMMIT}^{commit}")"
SHORT="${SHA::12}"
etape "commit ${SHORT} ($(git log -1 --format=%s "$SHA" | cut -c1-80)) ; $(node -v)"

LOG_DIR="${DIRECT_LOG_DIR:-${TMPDIR:-/tmp}/ci-direct}/${SHORT}"
mkdir -p "$LOG_DIR"
MACHINE="$(hostname -s)"
statut() { # état description
  [ "$STATUT" = 1 ] || return 0
  gh api -X POST "repos/${GH_REPO}/statuses/${SHA}" -f state="$1" -f context=direct-ci \
    -f description="$(printf '%s' "$2 (${MACHINE})" | cut -c1-140)" >/dev/null || echo "statut GitHub non publié" >&2
}

TRAVAIL="$(mktemp -d "${TMPDIR:-/tmp}/ci-direct-${SHORT}-XXXXXX")"
SRC="$TRAVAIL/src"
LABEL="direct-${SHORT}-$$"
PG_NOM="mammomesh-pg-${LABEL}"
REDIS_NOM="mammomesh-redis-${LABEL}"
export COMPOSE_PROJECT_NAME="mammomesh-${LABEL}"
nettoyer() {
  docker rm -f "$PG_NOM" "$REDIS_NOM" >/dev/null 2>&1 || true
  git -C "$ROOT" worktree remove --force "$SRC" >/dev/null 2>&1 || true
  rm -rf "$TRAVAIL" 2>/dev/null || true
}
trap nettoyer EXIT
trap 'exit 130' INT TERM HUP
git worktree add -q --detach "$SRC" "$SHA"
GO_VERSION="$(awk '/^toolchain go/ {sub(/^toolchain go/,""); print; exit}' "$SRC/backend/go.mod")"
[ -n "$GO_VERSION" ] || GO_VERSION="$(awk '/^go [0-9]/ {print $2; exit}' "$SRC/backend/go.mod")"
export GOTOOLCHAIN="go${GO_VERSION}"
export GOFLAGS="${GOFLAGS:-} -modcacherw"

job() { # nom commande… (lancée dans la copie propre, journal à part)
  local nom="$1"; shift
  local t0; t0=$(date +%s)
  etape "${nom} (journal : ${LOG_DIR}/${nom}.log)"
  # Sous-shell en arrière-plan puis wait : dans un « if », set -e serait ignoré et une étape en échec passerait.
  (cd "$SRC" && "$@") >"${LOG_DIR}/${nom}.log" 2>&1 &
  if ! wait "$!"; then
    tail -40 "${LOG_DIR}/${nom}.log"
    echo "== ${nom} : ÉCHEC"
    statut failure "${nom} en échec"
    exit 1
  fi
  echo "== ${nom} : OK ($(( $(date +%s) - t0 )) s)"
}
postgres_neuf() { # base : service postgres du job (vide à chaque job, comme sur GitHub)
  docker rm -f "$PG_NOM" >/dev/null 2>&1 || true
  docker run -d --name "$PG_NOM" -p "127.0.0.1:${PG_PORT}:5432" -e POSTGRES_PASSWORD=postgres -e POSTGRES_DB="$1" "$PG_IMAGE" >/dev/null
  for _ in $(seq 1 60); do
    docker exec "$PG_NOM" pg_isready -U postgres -d "$1" >/dev/null 2>&1 && sleep 1 && return 0
    sleep 1
  done
  echo "Postgres de test indisponible" >&2; return 1
}
redis_neuf() {
  docker rm -f "$REDIS_NOM" >/dev/null 2>&1 || true
  docker run -d --name "$REDIS_NOM" -p "127.0.0.1:${REDIS_PORT}:6379" "$REDIS_IMAGE" >/dev/null
  for _ in $(seq 1 30); do
    docker exec "$REDIS_NOM" redis-cli ping >/dev/null 2>&1 && return 0
    sleep 1
  done
  echo "Redis de test indisponible" >&2; return 1
}
python_312() { # setup-python « 3.12 » : interpréteur 3.12 sans paquet supplémentaire
  if command -v uv >/dev/null; then uv venv -q --python "$PYTHON_VERSION" "$TRAVAIL/venv-$1"
  else "python${PYTHON_VERSION}" -m venv "$TRAVAIL/venv-$1"; fi
  PATH="$TRAVAIL/venv-$1/bin:$PATH"
  python --version | grep -q "^Python ${PYTHON_VERSION}\." || { echo "Python ${PYTHON_VERSION} attendu" >&2; return 1; }
}

job_backend() {
  postgres_neuf mammomesh_test
  redis_neuf
  cd backend
  test -z "$(gofmt -l .)" || (gofmt -l . && exit 1)
  go vet ./...
  DATABASE_URL_TEST="postgres://postgres:postgres@localhost:${PG_PORT}/mammomesh_test?sslmode=disable" \
  REDIS_URL_TEST="redis://localhost:${REDIS_PORT}/0" \
    bash -c 'go test -race -count=1 -coverpkg=./internal/... -coverprofile=cover.out ./... && go tool cover -func=cover.out | tail -1'
}
job_web() {
  cd web
  npm ci
  npx nuxt typecheck
  npm test
  npm run build
}
job_engine() {
  python_312 engine
  cd engine
  python -m unittest discover -s tests -t . -v
  python -m mammomesh_engine.materiel
}
job_e2e() {
  postgres_neuf mammomesh_e2e
  (cd backend && CGO_ENABLED=0 go build -o bin/mammomesh ./cmd/mammomesh)
  # Workflow : npx playwright install --with-deps chromium (dépendances apt : sudo, absent ici).
  (cd web && npm ci && npm run build && npx playwright install chromium)
  cd web
  CI=true E2E_DATABASE_URL="postgres://postgres:postgres@localhost:${PG_PORT}/mammomesh_e2e?sslmode=disable" npx playwright test
}
job_images() {
  ./scripts/init-secrets.sh
  docker compose config --quiet
  docker compose build api web
  docker build deploy/backup
}

statut pending "tests en cours"
debut=$(date +%s)
if [ -f "$SRC/scripts/direct/coherence_test.sh" ]; then
  job coherence bash scripts/direct/coherence_test.sh
fi
job backend job_backend
job web job_web
job engine job_engine
job e2e job_e2e
job images job_images
duree=$(( ($(date +%s) - debut) / 60 ))
etape "tests verts sur ${SHORT} (${duree} min)"
statut success "backend + web + engine + e2e + images verts en ${duree} min"
