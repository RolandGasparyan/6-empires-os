#!/usr/bin/env bash
set -Eeuo pipefail

EXPECTED_SHA="${1:?usage: deploy-release.sh <verified-commit-sha>}"
COMPOSE_FILE="${COMPOSE_FILE:-config/docker-compose.prod.yml}"
HEALTH_URL="${HEALTH_URL:-https://api.6-empires.com/ready}"
WAIT_TIMEOUT_SECONDS="${WAIT_TIMEOUT_SECONDS:-180}"
ENV_FILE="${ENV_FILE:-.env}"
COMPOSE=(docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE")

case "$EXPECTED_SHA" in
  *[!0-9a-f]*|'') echo "invalid commit SHA: $EXPECTED_SHA" >&2; exit 2 ;;
esac

actual_sha="$(git rev-parse HEAD)"
if [[ "$actual_sha" != "$EXPECTED_SHA" ]]; then
  echo "refusing deploy: HEAD=$actual_sha, expected=$EXPECTED_SHA" >&2
  exit 1
fi

# Bootstrap .env from template if missing
if [[ ! -f "$ENV_FILE" ]]; then
  echo "[deploy] $ENV_FILE not found — bootstrapping from .env.example"
  cp .env.example "$ENV_FILE"
fi

# Generate or replace any secret that is missing, empty, or still a placeholder
generate_secret() {
  local key="$1" val
  val="$(openssl rand -hex 32)"
  if grep -Eq "^${key}=" "$ENV_FILE"; then
    sed -i "s|^${key}=.*|${key}=${val}|" "$ENV_FILE"
  else
    echo "${key}=${val}" >> "$ENV_FILE"
  fi
  echo "[deploy] generated ${key}"
}

needs_gen() {
  local key="$1"
  # Returns 0 (true) if the key needs to be generated
  if ! grep -Eq "^${key}=.+" "$ENV_FILE"; then
    return 0  # missing entirely
  fi
  if grep -Eq "^${key}=__CHANGE" "$ENV_FILE"; then
    return 0  # placeholder value
  fi
  if grep -Eq "^${key}=$" "$ENV_FILE"; then
    return 0  # empty value
  fi
  return 1  # has a valid value
}

for key in POSTGRES_PASSWORD JWT_SECRET FOUNDER_BOOTSTRAP_TOKEN; do
  if needs_gen "$key"; then
    generate_secret "$key"
  fi
done

# Sync POSTGRES_PASSWORD into DATABASE_URL and NEO4J_PASSWORD if they still have placeholders
PW=$(grep '^POSTGRES_PASSWORD=' "$ENV_FILE" | cut -d= -f2-)
if grep -q "__CHANGE_ME_STRONG__" "$ENV_FILE"; then
  sed -i "s|__CHANGE_ME_STRONG__|${PW}|g" "$ENV_FILE"
  echo "[deploy] synced POSTGRES_PASSWORD into DATABASE_URL and NEO4J_PASSWORD"
fi

# Also sync JWT_SECRET if it has a placeholder
if grep -q "__CHANGE_ME_64_HEX__" "$ENV_FILE"; then
  JWT=$(grep '^JWT_SECRET=' "$ENV_FILE" | cut -d= -f2-)
  sed -i "s|__CHANGE_ME_64_HEX__|${JWT}|g" "$ENV_FILE"
  echo "[deploy] synced JWT_SECRET placeholder"
fi

# Clear placeholder values for optional tokens (set to empty)
for key in OPENHUMAN_CORE_TOKEN OPENHUMAN_RUNTIME_URL OPENAI_API_KEY OPENHUMAN_CLIENT_ID OPENHUMAN_CLIENT_SECRET; do
  if grep -Eq "^${key}=__CHANGE" "$ENV_FILE" 2>/dev/null; then
    sed -i "s|^${key}=.*|${key}=|" "$ENV_FILE"
    echo "[deploy] cleared placeholder for ${key}"
  fi
done

# Print .env keys for debugging (values redacted)
echo "[deploy] .env keys present:"
grep -E '^[A-Z_]+=' "$ENV_FILE" | sed 's/=.*/=<redacted>/' || true

# Final validation
for key in POSTGRES_PASSWORD DATABASE_URL JWT_SECRET FOUNDER_BOOTSTRAP_TOKEN; do
  if ! grep -Eq "^${key}=[^[:space:]]+" "$ENV_FILE"; then
    echo "required production setting is still missing or empty: $key" >&2
    exit 1
  fi
done

# Source .env to export variables into the shell environment
set -a
source "$ENV_FILE"
set +a

"${COMPOSE[@]}" config --quiet
"${COMPOSE[@]}" build --pull api web

# Use the running project proxy for ACME challenges when available.
# A first installation can bind port 80 only if it is already free.
CERTBOT_CONF_VOLUME="${CERTBOT_CONF_VOLUME:-config_certbotconf}"
CERTBOT_WWW_VOLUME="${CERTBOT_WWW_VOLUME:-config_certbotwww}"
CERTBOT_CONF_DIR="${CERTBOT_CONF_DIR:-/var/lib/docker/volumes/${CERTBOT_CONF_VOLUME}/_data}"
CERTBOT_EMAIL="${CERTBOT_EMAIL:-${FOUNDER_EMAIL:-admin@6-empires.com}}"

cert_present() { [[ -s "${CERTBOT_CONF_DIR}/live/$1/fullchain.pem" && -s "${CERTBOT_CONF_DIR}/live/$1/privkey.pem" ]]; }

ensure_cert() {  # $1 = lineage/primary domain, remaining args = extra SANs
  local primary="$1"; shift
  if cert_present "$primary"; then
    echo "[deploy] TLS cert present for $primary"
    return 0
  fi
  local args=(-d "$primary") domain nginx_id
  local docker_args=(run --rm) challenge=(--standalone)
  for domain in "$@"; do args+=(-d "$domain"); done
  nginx_id="$("${COMPOSE[@]}" ps --status running -q nginx)" || return 1
  if [[ -n "$nginx_id" ]]; then
    challenge=(--webroot -w /var/www/certbot)
  else
    docker_args+=(-p 80:80)
  fi
  docker "${docker_args[@]}" \
    -v "${CERTBOT_CONF_VOLUME}:/etc/letsencrypt" \
    -v "${CERTBOT_WWW_VOLUME}:/var/www/certbot" \
    certbot/certbot certonly "${challenge[@]}" "${args[@]}" \
    --email "$CERTBOT_EMAIL" --agree-tos --no-eff-email --non-interactive || return 1
  cert_present "$primary"
}

echo "[deploy] ensuring TLS certificates…"
if ! ensure_cert 6-empires.com www.6-empires.com api.6-empires.com; then
  echo "[deploy] required TLS certificate is unavailable; release stopped" >&2
  exit 1
fi

# Optional booking reverse proxy: materialise its vhost into the always-loaded
# conf.d ONLY when a cert exists, so a missing booking cert can never crash the
# nginx that serves the main site. The source lives in nginx/optional/ and is
# re-applied every deploy, surviving `git reset --hard`.
BOOKING_SRC="deploy/nginx/optional/40-booking.conf"
BOOKING_DST="deploy/nginx/conf.d/40-booking.conf"
if [[ -f "$BOOKING_SRC" ]]; then
  if ensure_cert booking.6-empires.com; then
    cp "$BOOKING_SRC" "$BOOKING_DST"
    echo "[deploy] booking vhost enabled (cert present)"
  else
    rm -f "$BOOKING_DST"
    echo "[deploy] booking vhost skipped (no cert yet)"
  fi
fi

"${COMPOSE[@]}" up -d --wait --wait-timeout "$WAIT_TIMEOUT_SECONDS" postgres redis
"${COMPOSE[@]}" run --rm --no-deps api alembic upgrade head
"${COMPOSE[@]}" up -d --wait --wait-timeout "$WAIT_TIMEOUT_SECONDS"

"${COMPOSE[@]}" exec -T nginx nginx -t
"${COMPOSE[@]}" exec -T nginx nginx -s reload

# Wait for nginx to stabilize
echo "[deploy] waiting 15s for nginx to stabilize..."
sleep 15

# Show container status
"${COMPOSE[@]}" ps

# The externally served API must report readiness.
echo "[deploy] running health check..."
health_ok=false

# Try HTTPS (external)
for attempt in $(seq 1 6); do
  if health_body="$(curl --fail --silent --show-error --connect-timeout 5 --max-time 10 "$HEALTH_URL" 2>/dev/null)"; then
    if echo "$health_body" | python3 -c 'import json, sys; payload=json.load(sys.stdin); assert payload.get("status") == "ready", payload' 2>/dev/null; then
      health_ok=true
      echo "[deploy] health check passed (HTTPS)"
      break
    fi
  fi
  echo "[deploy] health check attempt $attempt failed, retrying in 10s..."
  sleep 10
done

if [[ "$health_ok" != true ]]; then
  echo "[deploy] external readiness check failed for $EXPECTED_SHA" >&2
  "${COMPOSE[@]}" ps
  exit 1
fi
echo "[deploy] verified $EXPECTED_SHA"
