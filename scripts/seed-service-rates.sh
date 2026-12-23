#!/usr/bin/env bash
#
# MCP-14 — Seed the three swift-dispatch vehicle-tier ServiceRates
# (Bike / Motorbike / Car) with distance-based ETB pricing into Fleetbase.
#
# The rates use Fleetbase's native `algo` rate calculation method so the
# minimum-fare floor is computed by Fleetbase itself (Console-editable, and
# identical for Console and API quotes):
#
#   base_fee + max(min_fare - base_fee, {distance_km} * per_km_rate)
#   = round(max(min_fare, base_fee + distance_km * per_km_rate))
#
# (Fleetbase rounds the algorithm fee to an integer before adding the integer
# base fee, which is mathematically the same as rounding the sum.)
#
# Vehicle tiers have no dedicated column in Fleetbase's service_rates schema,
# so the vehicle key is the first word of service_name, lowercased
# ("Bike Delivery" -> bike). See docs/pricing-api.md.
#
# Idempotent: re-running updates the existing rows (matched on
# company_uuid + service_name) and never creates duplicates; soft-deleted
# rows are restored rather than recreated.
#
# Usage:
#   bash scripts/seed-service-rates.sh
#
# Environment:
#   COMPOSE_CMD       Compose invocation for the stack (default "docker compose").
#                     Production VPS: COMPOSE_CMD="docker compose -f docker-compose.prod.yml"
#   ORGANIZATION      Organization/company name to seed (default "eyobs").
#   ORDER_TYPE_KEY    Order config key the rates serve (default "delivery").
#
# No secrets are required or embedded; everything runs through artisan tinker
# inside the application container.

set -euo pipefail

COMPOSE_CMD="${COMPOSE_CMD:-docker compose}"
ORGANIZATION="${ORGANIZATION:-eyobs}"
ORDER_TYPE_KEY="${ORDER_TYPE_KEY:-delivery}"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nFAIL: %s\n' "$*" >&2; exit 1; }

command -v jq >/dev/null || fail "jq is required"
docker version >/dev/null 2>&1 || fail "docker is required (set COMPOSE_CMD for a non-default invocation)"
case "$ORGANIZATION$ORDER_TYPE_KEY" in
  *[\"\'\\]*) fail "ORGANIZATION and ORDER_TYPE_KEY must not contain quotes" ;;
esac

# ---------------------------------------------------------------- seed
log "Seeding vehicle-tier service rates for organization '$ORGANIZATION' (order type '$ORDER_TYPE_KEY')"

SEED_JSON=$($COMPOSE_CMD exec -T application php artisan tinker --execute="$(cat <<PHP
\$organization = '$ORGANIZATION';
\$orderTypeKey = '$ORDER_TYPE_KEY';

\$tiers = [
    ['key' => 'bike',      'name' => 'Bike Delivery',      'base_fee' => 80,  'per_km' => 25, 'min_fare' => 100],
    ['key' => 'motorbike', 'name' => 'Motorbike Delivery', 'base_fee' => 120, 'per_km' => 35, 'min_fare' => 150],
    ['key' => 'car',       'name' => 'Car Delivery',       'base_fee' => 220, 'per_km' => 60, 'min_fare' => 280],
];

\$company = Fleetbase\Models\Company::where('name', \$organization)->first();
if (!\$company) {
    echo json_encode(['error' => "organization not found: {\$organization}"]);
    return;
}

\$orderConfig = Fleetbase\FleetOps\Models\OrderConfig::where('company_uuid', \$company->uuid)->where('key', \$orderTypeKey)->first();
if (!\$orderConfig) {
    echo json_encode(['error' => "order config not found: {\$orderTypeKey}"]);
    return;
}

\$results = [];
foreach (\$tiers as \$tier) {
    // The algorithm computes the variable (per-km) portion with the minimum
    // fare applied as max(min_fare - base_fee, distance_km * per_km); the
    // quoted total is base_fee + that, i.e. max(min_fare, base + per_km * km).
    \$algorithm = sprintf('max(%d, {distance_km} * %d)', \$tier['min_fare'] - \$tier['base_fee'], \$tier['per_km']);

    \$rate = Fleetbase\FleetOps\Models\ServiceRate::withTrashed()
        ->where('company_uuid', \$company->uuid)
        ->where('service_name', \$tier['name'])
        ->first();

    \$action = 'created';
    if (\$rate) {
        \$action = \$rate->trashed() ? 'restored' : 'updated';
        if (\$rate->trashed()) {
            \$rate->restore();
        }
    } else {
        \$rate = new Fleetbase\FleetOps\Models\ServiceRate(['company_uuid' => \$company->uuid, 'service_name' => \$tier['name']]);
    }

    \$rate->fill([
        'service_type'            => \$orderTypeKey,
        'order_config_uuid'       => \$orderConfig->uuid,
        'currency'                => 'ETB',
        'base_fee'                => \$tier['base_fee'],
        'rate_calculation_method' => 'algo',
        'algorithm'               => \$algorithm,
        // Not enforced by Fleetbase quote math; documents the intended range.
        'max_distance'            => 50,
        'max_distance_unit'       => 'km',
        'has_cod_fee'             => 0,
        'has_peak_hours_fee'      => 0,
        // Unused by the algo method; cleared so Console views stay clean.
        'per_meter_flat_rate_fee' => 0,
        'per_meter_unit'          => null,
    ])->save();

    \$results[] = [
        'key'         => \$tier['key'],
        'name'        => \$rate->service_name,
        'public_id'   => \$rate->public_id,
        'action'      => \$action,
        'base_fee'    => (int) \$rate->base_fee,
        'algorithm'   => \$rate->algorithm,
        'currency'    => \$rate->currency,
        'service_type'=> \$rate->service_type,
    ];
}

\$total = Fleetbase\FleetOps\Models\ServiceRate::where('company_uuid', \$company->uuid)->count();
echo json_encode(['organization' => \$company->name, 'rates' => \$results, 'total_rates_for_org' => \$total]);
PHP
)" | tail -1)

echo "$SEED_JSON" | jq -e '.rates | length == 3' >/dev/null \
  || fail "seeding failed: $SEED_JSON"

echo "$SEED_JSON" | jq -r '.rates[] | "  [\(.action)] \(.name) (\(.key)) — base \(.base_fee) ETB, algorithm: \(.algorithm), public_id: \(.public_id)"'
log "Organization now has $(echo "$SEED_JSON" | jq -r .total_rates_for_org) service rate(s); re-run is safe (upsert by name)."
