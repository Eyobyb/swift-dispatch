#!/usr/bin/env bash
#
# MCP-14 — Verify Fleetbase service-rate & distance pricing for the three
# swift-dispatch vehicle tiers (Bike, Motorbike, Car) end to end.
#
# What it checks, against the running stack:
#   1. The three ETB ServiceRates exist and are queryable through the public
#      API (GET /v1/service-rates) — the same rows the Console lists under
#      Operations -> Service Rates.
#   2. The pricing formula is exact: with the routed distance forced through
#      the quote request (distance=500m exercises the minimum-fare floor,
#      distance=2000m exercises per-km scaling), each quote must equal
#      round(max(min_fare, base_fee + km * per_km_rate)).
#   3. Natural quotes on two Addis Ababa routes:
#        short  (~0.3 km straight-line): Bole Medhanialem (8.9974,38.7892)
#                -> Edna Mall (8.9980,38.7866) — every tier must hit its
#                minimum fare.
#        medium (~5.9 km straight-line): Bole (8.9974,38.7892)
#                -> Piassa (9.0331,38.7501) — prices must scale with distance
#                and order strictly bike < motorbike < car.
#      When the deployment's quote distance provider is the straight-line
#      estimate (the default; see docs/pricing-api.md), the script also
#      compares amounts against the formula using the Vincenty distance it
#      computes locally (the same algorithm Fleetbase uses).
#   4. Reports the routing configuration and OSRM behavior.
#
# Usage:
#   bash scripts/verify-pricing.sh
#
# Environment:
#   API_URL           API base URL (default http://localhost:8000).
#   COMPOSE_CMD       Compose invocation used for credential/config lookup
#                     (default "docker compose"; production:
#                     "docker compose -f docker-compose.prod.yml").
#   ORGANIZATION      Organization that owns the rates (default "eyobs").
#   FLEETBASE_API_KEY API key to authenticate with. When unset, a dedicated
#                     'mcp14-pricing-verification' credential is created (via
#                     tinker) for ORGANIZATION and used. The key is never
#                     printed.
#
# Exits non-zero on any failed check.

set -euo pipefail

API_URL="${API_URL:-http://localhost:8000}"
COMPOSE_CMD="${COMPOSE_CMD:-docker compose}"
ORGANIZATION="${ORGANIZATION:-eyobs}"
FLEETBASE_API_KEY="${FLEETBASE_API_KEY:-}"
SERVICE_TYPE="delivery"

PASS_COUNT=0
FAIL_COUNT=0

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf '  PASS: %s\n' "$*"; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); printf '  FAIL: %s\n' "$*" >&2; }
jqget() { jq -r "$1 // empty"; }

summary() {
  printf '\n==> SUMMARY: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
  if [ "$FAIL_COUNT" -gt 0 ]; then
    echo "RESULT: FAIL"
    exit 1
  fi
  echo "RESULT: PASS — rates exist, minimum fare floors, distance scaling and bike < motorbike < car ordering all verified."
}

command -v python3 >/dev/null || { echo "FAIL: python3 is required" >&2; exit 1; }

check() { # check <description> <actual> <expected>
  local desc="$1" actual="$2" expected="$3"
  if [ "$actual" = "$expected" ]; then
    pass "$desc (got $actual)"
  else
    fail "$desc — expected $expected, got $actual"
  fi
}

# ---------------------------------------------------------------- health
log "Checking the API at $API_URL"
curl -fsS -m 15 "$API_URL/health" | grep -q '"status":"ok"' \
  || { fail "API is not healthy at $API_URL"; summary; exit 1; }
pass "API is healthy"

# ---------------------------------------------------------------- credentials
if [ -z "$FLEETBASE_API_KEY" ]; then
  log "No FLEETBASE_API_KEY set; ensuring a verification credential for '$ORGANIZATION'"
  CREDENTIAL_JSON=$($COMPOSE_CMD exec -T application php artisan tinker --execute="$(cat <<PHP
\$company = Fleetbase\Models\Company::where('name', '$ORGANIZATION')->first();
if (!\$company) { echo json_encode(['error' => 'organization not found: $ORGANIZATION']); return; }
\$user = Fleetbase\Models\User::where('company_uuid', \$company->uuid)->first();
if (!\$user) { echo json_encode(['error' => 'no user belongs to organization: $ORGANIZATION']); return; }
\$keys = Fleetbase\Models\ApiCredential::generateKeys();
\$credential = Fleetbase\Models\ApiCredential::firstOrCreate(
    ['company_uuid' => \$company->uuid, 'name' => 'mcp14-pricing-verification'],
    ['user_uuid' => \$user->uuid, 'key' => \$keys['key'], 'secret' => \$keys['secret'], 'api' => ['*']]
);
echo json_encode(['key' => \$credential->key]);
PHP
)" | tail -1)
  FLEETBASE_API_KEY=$(echo "$CREDENTIAL_JSON" | jqget .key)
  [ -n "$FLEETBASE_API_KEY" ] || { fail "could not resolve API credential: $CREDENTIAL_JSON"; summary; exit 1; }
fi
pass "API credential resolved (key prefix: ${FLEETBASE_API_KEY:0:8}...)"

AUTH=(-H "Authorization: Bearer $FLEETBASE_API_KEY" -H 'Content-Type: application/json')

# ---------------------------------------------------------------- 1. rates exist & are API-queryable
log "Checking the three vehicle-tier rates via GET /v1/service-rates"
RATES_JSON=$(curl -fsS "${AUTH[@]}" "$API_URL/v1/service-rates" || true)
[ -n "$RATES_JSON" ] || { fail "GET /v1/service-rates returned nothing"; summary; exit 1; }

declare -a TIER_NAMES=("Bike Delivery" "Motorbike Delivery" "Car Delivery")

base_for()  { case "$1" in "Bike Delivery") echo 80 ;; "Motorbike Delivery") echo 120 ;; "Car Delivery") echo 220 ;; esac; }
min_for()   { case "$1" in "Bike Delivery") echo 100 ;; "Motorbike Delivery") echo 150 ;; "Car Delivery") echo 280 ;; esac; }
perkm_for() { case "$1" in "Bike Delivery") echo 25 ;; "Motorbike Delivery") echo 35 ;; "Car Delivery") echo 60 ;; esac; }

for name in "${TIER_NAMES[@]}"; do
  ROW=$(echo "$RATES_JSON" | jq -c --arg n "$name" '.[] | select(.service_name == $n)' | head -1)
  [ -n "$ROW" ] || { fail "rate '$name' not found via API"; continue; }
  check "$name: currency" "$(echo "$ROW" | jqget .currency)" "ETB"
  check "$name: service_type" "$(echo "$ROW" | jqget .service_type)" "$SERVICE_TYPE"
  check "$name: rate_calculation_method" "$(echo "$ROW" | jqget .rate_calculation_method)" "algo"
  check "$name: base_fee" "$(echo "$ROW" | jqget .base_fee)" "$(base_for "$name")"
  ALGO_DELTA=$(( $(min_for "$name") - $(base_for "$name") ))
  EXPECTED_ALGO="max($ALGO_DELTA, {distance_km} * $(perkm_for "$name"))"
  check "$name: algorithm" "$(echo "$ROW" | jqget .algorithm)" "$EXPECTED_ALGO"
  pass "$name: queryable via API (id: $(echo "$ROW" | jqget .id))"
done

# ---------------------------------------------------------------- helpers
# quote <pickup> <dropoff> [extra query] -> echoes response JSON
quote() {
  local pickup="$1" dropoff="$2" extra="${3:-}"
  curl -fsS "${AUTH[@]}" \
    "$API_URL/v1/service-quotes?preview=1&service_type=$SERVICE_TYPE&currency=ETB&pickup=$pickup&dropoff=$dropoff$extra"
}

# amount_for <quote json> <service name> -> amount
amount_for() {
  echo "$1" | jq -r --arg n "$2" '.[] | select(.service_name == $n) | .amount' | head -1
}

# expected_amount <service name> <distance meters> — rounds exactly like
# Fleetbase: base_fee + round(max(min-base, km * per_km)) with km = meters/1000.
expected_amount() {
  local name="$1" meters="$2"
  python3 - "$meters" "$(base_for "$name")" "$(min_for "$name")" "$(perkm_for "$name")" <<'PY'
import sys
meters, base, min_fare, per_km = (float(a) for a in sys.argv[1:5])
km = meters / 1000.0
# PHP round() is half-away-from-zero; amounts are positive here.
import math
def php_round(x):
    return math.floor(x + 0.5)
fee = php_round(max(min_fare - base, km * per_km))
print(int(base + fee))
PY
}

# ---------------------------------------------------------------- 2. exact formula via forced distance
log "Verifying the pricing formula exactly (forced distance, preview quotes)"
for dist_m in 500 2000; do
  if ! QJSON=$(quote "8.9974,38.7892" "8.9980,38.7866" "&distance=$dist_m"); then
    fail "quote request failed for distance=$dist_m"
    continue
  fi
  for name in "${TIER_NAMES[@]}"; do
    actual=$(amount_for "$QJSON" "$name")
    expected=$(expected_amount "$name" "$dist_m")
    check "$name: quote at ${dist_m}m" "$actual" "$expected"
  done
done
info "distance=500m exercises the minimum-fare floor; distance=2000m exercises per-km scaling"

# ---------------------------------------------------------------- 3a. short route: minimum fare floor
SHORT_PICKUP="8.9974,38.7892"
SHORT_DROPOFF="8.9980,38.7866"
MEDIUM_PICKUP="8.9974,38.7892"
MEDIUM_DROPOFF="9.0331,38.7501"

log "Short route: Bole Medhanialem -> Edna Mall (minimum-fare floor)"
if ! SHORT_JSON=$(quote "$SHORT_PICKUP" "$SHORT_DROPOFF"); then
  fail "short-route quote request failed"
  summary
fi
for name in "${TIER_NAMES[@]}"; do
  actual=$(amount_for "$SHORT_JSON" "$name")
  check "$name: short trip equals minimum fare" "$actual" "$(min_for "$name")"
done

# ---------------------------------------------------------------- 3b. medium route: scaling + strict ordering
log "Medium route: Bole -> Piassa (scaling and bike < motorbike < car)"
if ! MEDIUM_JSON=$(quote "$MEDIUM_PICKUP" "$MEDIUM_DROPOFF"); then
  fail "medium-route quote request failed"
  summary
fi
BIKE_AMT=$(amount_for "$MEDIUM_JSON" "Bike Delivery")
MOTO_AMT=$(amount_for "$MEDIUM_JSON" "Motorbike Delivery")
CAR_AMT=$(amount_for "$MEDIUM_JSON" "Car Delivery")

if [ -n "$BIKE_AMT" ] && [ -n "$MOTO_AMT" ] && [ -n "$CAR_AMT" ]; then
  if [ "$BIKE_AMT" -lt "$MOTO_AMT" ] && [ "$MOTO_AMT" -lt "$CAR_AMT" ]; then
    pass "medium trip ordering: bike ($BIKE_AMT) < motorbike ($MOTO_AMT) < car ($CAR_AMT)"
  else
    fail "medium trip ordering violated: bike=$BIKE_AMT motorbike=$MOTO_AMT car=$CAR_AMT"
  fi
  for name in "${TIER_NAMES[@]}"; do
    medium=$(amount_for "$MEDIUM_JSON" "$name")
    short=$(amount_for "$SHORT_JSON" "$name")
    if [ "$medium" -gt "$short" ]; then
      pass "$name: medium trip ($medium ETB) costs more than short trip ($short ETB)"
    else
      fail "$name: price did not scale with distance (medium=$medium short=$short)"
    fi
  done
else
  fail "medium trip returned incomplete quotes: bike=$BIKE_AMT motorbike=$MOTO_AMT car=$CAR_AMT"
fi

# ---------------------------------------------------------------- 3c. natural-route amounts vs formula (straight-line deployments)
ROUTING_JSON=$($COMPOSE_CMD exec -T application php artisan tinker --execute="$(cat <<'PHP'
echo json_encode([
    'distance_matrix_provider' => config('fleetops.distance_matrix.provider') ?: 'calculate',
    'routing_engine' => Fleetbase\FleetOps\Support\Routing\RoutingEngineResolver::resolve(),
    'server_routing' => Fleetbase\FleetOps\Support\Routing\RoutingProviderPolicy::settings()['server_routing'],
]);
PHP
)" | tail -1)
PROVIDER=$(echo "$ROUTING_JSON" | jqget .distance_matrix_provider)
ENGINE=$(echo "$ROUTING_JSON" | jqget .routing_engine)

if [ "$PROVIDER" = "calculate" ]; then
  log "Quote distance provider is 'calculate' (Vincenty straight-line) — comparing natural quotes to the formula"
  DIST_M=$(python3 - "$SHORT_PICKUP" "$SHORT_DROPOFF" <<'PY'
import math, sys
def vincenty_m(p1, p2):
    (lat1, lon1), (lat2, lon2) = p1, p2
    lat1, lon1, lat2, lon2 = (math.radians(v) for v in (lat1, lon1, lat2, lon2))
    dlon = lon2 - lon1
    a = (math.cos(lat2) * math.sin(dlon)) ** 2 + (math.cos(lat1) * math.sin(lat2) - math.sin(lat1) * math.cos(lat2) * math.cos(dlon)) ** 2
    b = math.sin(lat1) * math.sin(lat2) + math.cos(lat1) * math.cos(lat2) * math.cos(dlon)
    return 6371000 * math.atan2(math.sqrt(a), b)
lat1, lon1 = (float(v) for v in sys.argv[1].split(','))
lat2, lon2 = (float(v) for v in sys.argv[2].split(','))
print(int(vincenty_m((lat1, lon1), (lat2, lon2))))
PY
)
  info "straight-line distance used by quotes: ${DIST_M}m"
  for name in "${TIER_NAMES[@]}"; do
    actual=$(amount_for "$SHORT_JSON" "$name")
    expected=$(expected_amount "$name" "$DIST_M")
    check "$name: natural short-quote matches formula" "$actual" "$expected"
  done
else
  info "Quote distance provider is '$PROVIDER' (road routing) — natural-route amounts are provider-dependent; formula checks above already cover the math."
fi

# ---------------------------------------------------------------- 4. routing report
log "Routing behavior"
info "quote distance provider: $PROVIDER (env DISTANCE_MATRIX_PROVIDER; unset = straight-line estimate)"
info "organization routing engine: $ENGINE (orders/ETAs)"
info "OSRM: the server never calls the public demo server (router.project-osrm.org);"
info "      OSRM is used only when an organization selects it AND a private OSRM host is configured (OSRM_HOST / settings)."
OSRM_STATUS=$(curl -sS -o /dev/null -w '%{http_code}' -m 5 "https://router.project-osrm.org/route/v1/driving/38.7892,8.9974;38.7866,8.9980?overview=false" 2>/dev/null || echo "unreachable")
info "public OSRM demo reachability from this host: $OSRM_STATUS (informational only; Fleetbase does not depend on it)"
info "fallback when no road engine is configured/reachable: Vincenty straight-line distance, no road-factor adjustment."

# ---------------------------------------------------------------- summary
summary
