#!/usr/bin/env bash
# Cohérence du repli direct avec le workflow GitHub (décision d'Olivier du 30/11/2026 : Actions en dernier recours) :
# échoue dès que .github/workflows/ci.yml change un élément que scripts/direct/ci.sh rejoue (commande d'un job,
# version d'outil, image de service) ou ajoute un job, une étape « run » ou un workflow.
# Contrôle textuel, sans réseau ni Docker. Lancé par scripts/direct/ci.sh (job « coherence »).
#
#   bash scripts/direct/coherence_test.sh
# shellcheck disable=SC2016  # motifs cherchés tels quels
set -euo pipefail
cd "$(dirname "$0")/../.."
W=.github/workflows
CI_YML=$W/ci.yml
CI_SH=scripts/direct/ci.sh
ECHECS=0
ko() { echo "INCOHÉRENT : $*"; ECHECS=1; }
contient() { grep -qF -- "$2" "$1" || ko "$3 : « $2 » absent de $1"; }
paire() { contient "$1" "$2" "$5 (workflow)"; contient "$3" "$4" "$5 (repli)"; }
jobs_de() { awk '/^jobs:/{j=1; next} j && /^  [a-z0-9_-]+:$/ {sub(/^  /,""); sub(/:$/,""); print}' "$1" | sort | tr '\n' ' '; }
nb_run() { grep -cE '^[[:space:]]+(- )?run:' "$1" || true; }
attendu() { [ "$2" = "$3" ] || ko "$4 de $1 : « $2 » ≠ « $3 » (repli à mettre à jour, puis ce contrôle)"; }

for f in "$W"/*.yml; do
  case "$f" in "$CI_YML") ;; *) ko "workflow ${f} inconnu du repli (scripts/direct)" ;; esac
done

attendu "$CI_YML" "$(jobs_de "$CI_YML")" "backend e2e engine images web " "jobs"
attendu "$CI_YML" "$(nb_run "$CI_YML")" 19 "nombre d'étapes run"
for j in backend web engine e2e images; do contient "$CI_SH" "job ${j} job_${j}" "job rejoué"; done
# Versions et services
attendu "$CI_YML" "$(grep -c 'go-version-file: backend/go.mod' "$CI_YML")" 2 "version de Go (backend/go.mod)"
contient "$CI_SH" 'GOTOOLCHAIN="go${GO_VERSION}"' "version de Go"
attendu "$CI_YML" "$(grep -c 'node-version: 24' "$CI_YML")" 2 "version de Node"
contient "$CI_SH" 'NODE_MAJEUR=24' "version de Node"
paire "$CI_YML" 'python-version: "3.12"' "$CI_SH" 'PYTHON_VERSION=3.12' "version de Python"
attendu "$CI_YML" "$(grep -c 'image: postgres:18-alpine' "$CI_YML")" 2 "images Postgres"
contient "$CI_SH" 'PG_IMAGE=postgres:18-alpine' "image Postgres"
paire "$CI_YML" 'image: redis:8-alpine' "$CI_SH" 'REDIS_IMAGE=redis:8-alpine' "image Redis"
paire "$CI_YML" 'POSTGRES_DB: mammomesh_test' "$CI_SH" 'postgres_neuf mammomesh_test' "base du backend"
paire "$CI_YML" 'POSTGRES_DB: mammomesh_e2e' "$CI_SH" 'postgres_neuf mammomesh_e2e' "base de l'e2e"
# backend
paire "$CI_YML" 'run: test -z "$(gofmt -l .)" || (gofmt -l . && exit 1)' "$CI_SH" 'test -z "$(gofmt -l .)" || (gofmt -l . && exit 1)' "backend"
paire "$CI_YML" 'run: go vet ./...' "$CI_SH" '  go vet ./...' "backend"
paire "$CI_YML" 'run: go test -race -count=1 -coverpkg=./internal/... -coverprofile=cover.out ./... && go tool cover -func=cover.out | tail -1' \
  "$CI_SH" 'go test -race -count=1 -coverpkg=./internal/... -coverprofile=cover.out ./... && go tool cover -func=cover.out | tail -1' "backend"
paire "$CI_YML" 'DATABASE_URL_TEST: postgres://postgres:postgres@localhost:5432/mammomesh_test?sslmode=disable' \
  "$CI_SH" 'DATABASE_URL_TEST="postgres://postgres:postgres@localhost:${PG_PORT}/mammomesh_test?sslmode=disable"' "base de test"
paire "$CI_YML" 'REDIS_URL_TEST: redis://localhost:6379/0' "$CI_SH" 'REDIS_URL_TEST="redis://localhost:${REDIS_PORT}/0"' "Redis de test"
# web
for c in 'npm ci' 'npx nuxt typecheck' 'npm test' 'npm run build'; do paire "$CI_YML" "run: $c" "$CI_SH" "  $c" "web"; done
# engine
for c in 'python -m unittest discover -s tests -t . -v' 'python -m mammomesh_engine.materiel'; do paire "$CI_YML" "run: $c" "$CI_SH" "  $c" "engine"; done
# e2e
paire "$CI_YML" 'run: cd backend && CGO_ENABLED=0 go build -o bin/mammomesh ./cmd/mammomesh' "$CI_SH" '(cd backend && CGO_ENABLED=0 go build -o bin/mammomesh ./cmd/mammomesh)' "e2e"
paire "$CI_YML" 'run: cd web && npm ci && npm run build && npx playwright install --with-deps chromium' "$CI_SH" '(cd web && npm ci && npm run build && npx playwright install chromium)' "e2e (sans --with-deps : pas de sudo)"
paire "$CI_YML" 'run: npx playwright test' "$CI_SH" 'npx playwright test' "e2e"
paire "$CI_YML" 'E2E_DATABASE_URL: postgres://postgres:postgres@localhost:5432/mammomesh_e2e?sslmode=disable' \
  "$CI_SH" 'E2E_DATABASE_URL="postgres://postgres:postgres@localhost:${PG_PORT}/mammomesh_e2e?sslmode=disable"' "base de l'e2e"
# images
for c in './scripts/init-secrets.sh' 'docker compose config --quiet' 'docker compose build api web' 'docker build deploy/backup'; do
  paire "$CI_YML" "run: $c" "$CI_SH" "  $c" "images"
done

if [ "$ECHECS" = 0 ]; then echo "replis directs cohérents avec les workflows"; else exit 1; fi
