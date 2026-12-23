# Pricing API — Fleetbase Service Rates & Distance Pricing (MCP-14)

This document is the API contract for swift-dispatch distance-based delivery
pricing. It describes the three seeded vehicle-tier ServiceRates, the exact
public API endpoints for rates and quotes, the pricing formula (including the
minimum-fare behavior), distance/routing semantics, and how to operate the
rates. The next milestone ticket **M3.2** (swift-dispatch-web `/api/quote`
proxy) builds directly on this contract.

All values below were verified against the running stack with
`scripts/verify-pricing.sh` (36 checks).

## 1. Pricing schedule

| Vehicle tier | Vehicle key | ServiceRate name     | Base fee | Per-km rate | Minimum fare | Currency |
|--------------|-------------|----------------------|----------|-------------|--------------|----------|
| Bike         | `bike`      | Bike Delivery        | 80 ETB   | 25 ETB/km   | 100 ETB      | ETB      |
| Motorbike    | `motorbike` | Motorbike Delivery   | 120 ETB  | 35 ETB/km   | 150 ETB      | ETB      |
| Car          | `car`       | Car Delivery         | 220 ETB  | 60 ETB/km   | 280 ETB      | ETB      |

Target formula (what every quote computes):

```
price_etb = round(max(min_fare, base_fee + distance_km * per_km_rate))
```

## 2. Fleetbase representation (ServiceRate schema)

Each tier is one row in Fleetbase's native `service_rates` table, created by
`scripts/seed-service-rates.sh`:

| Field                     | Value (Bike example)          | Notes |
|---------------------------|-------------------------------|-------|
| `service_name`            | `Bike Delivery`               | Vehicle key = first word, lowercased (`bike`) — see below |
| `service_type`            | `delivery`                    | Matches the organization's `delivery` OrderConfig |
| `order_config_uuid`       | *(delivery order config)*     | Links the rate to the delivery order type |
| `currency`                | `ETB`                         | |
| `base_fee`                | `80`                          | Integer **major** units (80 = 80 ETB, not santim) |
| `rate_calculation_method` | `algo`                        | Fleetbase "Algorithm" method — native to Console & API |
| `algorithm`               | `max(20, {distance_km} * 25)` | Computes the variable portion incl. the fare floor |
| `max_distance` / `max_distance_unit` | `50` / `km`        | Documentary only; Fleetbase quote math does not enforce it |
| `has_cod_fee` / `has_peak_hours_fee` | `0`                | No surcharges; COD/peak toggles stay off |
| `service_area_uuid` / `zone_uuid`    | `null`             | Rates apply everywhere (no geographic restriction) |

### Why `algo` (and how the minimum fare works)

Fleetbase has **no native "minimum fare" field**. The minimum is implemented
with Fleetbase's native `algo` calculation method, which the Console exposes
as "Algorithm" with `max()`, `min()`, `ceil()`, `floor()`, `round()` and
documented variables (`{distance_km}`, `{distance_m}`, `{time_min}`, `{stops}`,
`{base_fee}`, …). A quote's total is:

```
total = base_fee + round(algorithm_result)
```

so the seeded algorithm is:

```
max(min_fare - base_fee, {distance_km} * per_km_rate)
```

which yields exactly `round(max(min_fare, base_fee + km * per_km_rate))`
(Fleetbase rounds the algorithm fee to an integer before adding the integer
base fee — for integer base fees this equals rounding the sum). Console
operators can edit both the base fee and the formula without code changes,
and Console quotes (order creation) and API quotes stay identical because
both run the same `ServiceRate::quoteFromPreliminaryData()` code path.

Seeded algorithms:

| Tier      | base_fee | algorithm                       | = max(min, base + km·rate) |
|-----------|----------|---------------------------------|----------------------------|
| Bike      | 80       | `max(20, {distance_km} * 25)`   | min 100, 25 ETB/km  |
| Motorbike | 120      | `max(30, {distance_km} * 35)`   | min 150, 35 ETB/km  |
| Car       | 220      | `max(60, {distance_km} * 60)`   | min 280, 60 ETB/km  |

### Vehicle key

Fleetbase's `service_rates` schema has no `meta` column (verified against the
migration set and the live table), and `_key` is reserved by Fleetbase for
API-credential tracking. The vehicle key is therefore a **documented
convention on `service_name`**: the first word, lowercased —
`"Bike Delivery" → bike`, `"Motorbike Delivery" → motorbike`,
`"Car Delivery" → car`. Quote responses carry `service_rate_name`, so M3.2
maps quotes to tiers with that table. `service_type` stays `delivery` for all
three tiers (it selects the order config, not the vehicle).

## 3. Public API endpoints

Base URL: local `http://localhost:8000`, production `https://<API_DOMAIN>`
(Caddy routes `/v1/*` to the API). Auth: `Authorization: Bearer <API key>`
(the key must belong to the organization that owns the rates).

### 3.1 List service rates — `GET /v1/service-rates`

Returns the organization's rates as a bare JSON array (no envelope).

```bash
curl -H "Authorization: Bearer $FLEETBASE_API_KEY" \
  https://api.example.com/v1/service-rates
```

```json
[
  {
    "id": "service_0tfgtx8qks",
    "service_name": "Bike Delivery",
    "service_type": "delivery",
    "base_fee": 80,
    "rate_calculation_method": "algo",
    "algorithm": "max(20, {distance_km} * 25)",
    "per_meter_flat_rate_fee": 0,
    "per_meter_unit": null,
    "max_distance_unit": "km",
    "max_distance": 50,
    "has_cod_fee": false,
    "cod_calculation_method": null,
    "cod_flat_fee": 0,
    "cod_percent": 0,
    "has_peak_hours_fee": false,
    "peak_hours_calculation_method": null,
    "peak_hours_flat_fee": 0,
    "peak_hours_percent": 0,
    "peak_hours_start": null,
    "peak_hours_end": null,
    "currency": "ETB",
    "duration_terms": null,
    "estimated_days": 0,
    "updated_at": "2026-12-23T04:30:00.000000Z",
    "created_at": "2026-12-23T04:30:00.000000Z"
  }
]
```

Notes:

- `id` is the ServiceRate **public id** (`public_id`, generated as
  `service_<random>`); it is stable per rate and safe to store.
- The internal/console API (`/int/v1/service-rates`, session auth) returns
  the same rows with internal `uuid`s added.
- Rate management endpoints `POST/PUT/DELETE /v1/service-rates[/:id]` also
  exist; the seed script writes directly via the model instead so it works
  without API credentials.

### 3.2 Get a quote — `GET /v1/service-quotes`

Query parameters:

| Param         | Required | Description |
|---------------|----------|-------------|
| `pickup`      | yes*     | `"latitude,longitude"` (e.g. `8.9974,38.7892`) or a `place_*` public id |
| `dropoff`     | yes*     | same format |
| `waypoints`   | *        | alternative to pickup/dropoff for multi-stop routes |
| `service_type`| no       | filter by rate service type; use `delivery` |
| `currency`    | no       | ISO-4217 code, 3 letters; use `ETB` |
| `service`     | no       | single rate `uuid` (internal) — omit to get all tiers |
| `distance`    | no       | distance **in meters**; when omitted the server routes the coordinates |
| `time`        | no       | time in seconds; pairs with `distance` |
| `preview`     | no       | `1` = compute without storing a ServiceQuote row (use for price displays) |
| `single`      | no       | `1` = return only the cheapest quote |

\* `payload` (a stored payload public id) can replace pickup/dropoff/waypoints.

```bash
curl -H "Authorization: Bearer $FLEETBASE_API_KEY" \
  "https://api.example.com/v1/service-quotes?preview=1&service_type=delivery&currency=ETB&pickup=8.9974,38.7892&dropoff=9.0331,38.7501"
```

Response (bare array, one entry per applicable rate, cheapest first is *not*
guaranteed — sort client-side):

```json
[
  {
    "id": null,
    "service_rate_name": "Bike Delivery",
    "service_name": "Bike Delivery",
    "service_rate": "service_0tfgtx8qks",
    "items": [
      { "id": null, "details": "Base Fee", "amount": 80, "currency": "ETB", "code": "BASE_FEE" },
      { "id": null, "details": "Service Fee", "amount": 146, "currency": "ETB", "code": "BASE_FEE" }
    ],
    "request_id": "request_4sjagceowe",
    "amount": 226,
    "currency": "ETB",
    "meta": { "preliminary_data": { "pickup": "8.9974,38.7892", "dropoff": "9.0331,38.7501", "currency": "ETB" } },
    "updated_at": null,
    "created_at": null
  }
]
```

(`id`, item `id`s and timestamps are populated for stored quotes — i.e. when
`preview` is omitted.)

For M3.2: match each quote to a vehicle tier via `service_rate_name`
(`bike`/`motorbike`/`car` = first word lowercased) and present `amount` as
the price in ETB. Pass `preview=1` while the customer is only comparing
prices; request a stored quote (no `preview`) when the price must be attached
to an order. Stored quotes expire after 48 h
(`fleetops:purge-service-quotes`).

## 4. Units & rounding conventions

- **Money**: all `amount`/`base_fee`/`fee` fields are integers in **major
  currency units** (ETB), not santim/cents. 80 means 80 ETB. (Fleetbase's
  `Money` cast stores `numbersOnly(value)`; there is no minor-unit layer.)
- **Distance**: `distance` input and internal distances are **meters**.
  The algorithm's `{distance_km}` variable is kilometers with full float
  precision; `{distance_m}` is meters.
- **Rounding**: the algorithm result is rounded to the nearest integer
  (half away from zero), then added to the integer `base_fee`. Quote
  `amount` and item `amount`s are always integers.
- Note: Fleetbase formats `formatted_amount` display strings via a
  minor-unit money formatter; ignore formatting strings and use the integer
  `amount` fields.

## 5. Distance & routing behavior

Two separate routing decisions exist in Fleetbase:

1. **Quote distance** (`ServiceQuoteController`): uses
   `fleetops.distance_matrix.provider` = env `DISTANCE_MATRIX_PROVIDER`.
   Unset (default) → `calculate`: **Vincenty great-circle straight-line
   distance** between the route's stops (origin → destinations summed), with
   an estimated time of `distance / 100 m/s × DRIVING_TIME_MULTIPLIER`. No
   urban road factor is applied.
2. **Order routing/ETAs** (`RoutingEngineResolver`): organization engine →
   platform default (Valhalla) → `calculate`. The same straight-line
   fallback applies when no engine is configured or a request fails.

**OSRM**: the server **never** calls the public demo server
(`router.project-osrm.org`); Fleetbase's routing policy only allows OSRM when
an organization selects it *and* a private OSRM host is configured
(`OSRM_HOST`, Admin → Fleet-Ops → Routing, or per-organization settings).
If a private OSRM/Valhalla host is set but unreachable or times out, distance
calls fall back to the straight-line estimate (a warning is logged) — quotes
still return, never a zero distance. Google routing requires
`GOOGLE_MAPS_API_KEY` and is disabled by default.

Current deployment: no `DISTANCE_MATRIX_PROVIDER`, no `VALHALLA_HOST` →
quotes use the straight-line estimate (≈0.29 km for the short test route,
≈5.85 km for the medium one). If a road engine is enabled later, quoted
distances (and prices) will reflect road distance; the pricing formula and
the minimum-fare floor are unchanged. Passing explicit `distance`/`time`
parameters to `/v1/service-quotes` bypasses routing entirely (useful for
testing and for clients that already routed the trip).

## 6. Operating the rates

- **Console editing**: Operations → Service Rates → open "Bike Delivery" —
  the base fee is a money input; the formula is in the "Algorithm" panel
  (rate calculation method must stay `Algorithm`). Changes apply
  immediately to both Console and API quotes. To change e.g. the bike
  per-km rate to 30 ETB, edit the formula to `max(20, {distance_km} * 30)`
  (keep `max(20, …)` so the 100 ETB floor survives, with `20 = min − base`).
- **Re-seeding**: `scripts/seed-service-rates.sh` upserts by
  (`company_uuid`, `service_name`) — re-running applies the schedule values
  again and restores soft-deleted rates. It does not touch rates it didn't
  create except the three named ones.
- **Adding a tier**: add a row to the `tiers` array in the seed script
  (name must be `"<Key> Delivery"`) and re-run.

## 7. Running the scripts

Local Docker stack (docs/local-setup.md):

```bash
bash scripts/seed-service-rates.sh       # idempotent, safe to re-run
bash scripts/verify-pricing.sh           # 36 checks, exits non-zero on failure
```

Environment overrides:

| Env | Default | Purpose |
|-----|---------|---------|
| `COMPOSE_CMD` | `docker compose` | Compose invocation. Production: `docker compose -f docker-compose.prod.yml` (run on the VPS from the repo root, docs/vps-deployment.md) |
| `ORGANIZATION` | `eyobs` | Organization (company name) that owns the rates |
| `ORDER_TYPE_KEY` | `delivery` | Order config key the rates serve |
| `API_URL` | `http://localhost:8000` | API base for verification. Production: `https://<API_DOMAIN>` |
| `FLEETBASE_API_KEY` | *(auto-provisioned)* | API key for verification; must belong to `ORGANIZATION`. When unset, a dedicated `mcp14-pricing-verification` credential is created (and reused) — the key is never printed |

Production VPS (162.35.60.17), from the deployed repo root:

```bash
COMPOSE_CMD="docker compose -f docker-compose.prod.yml" \
ORGANIZATION="eyobs" \
API_URL="https://<API_DOMAIN>" \
  bash scripts/seed-service-rates.sh

COMPOSE_CMD="docker compose -f docker-compose.prod.yml" \
ORGANIZATION="eyobs" \
API_URL="https://<API_DOMAIN>" \
  bash scripts/verify-pricing.sh
```

No secrets are embedded in either script; credentials are read from the
environment or created inside the application container.

## 8. Acceptance mapping (MCP-14)

- Seeding is duplicate-free on re-run — the script reports
  `total_rates_for_org` (3) and upserts in place.
- Console visibility — Console lists the same `service_rates` rows the API
  returns; `verify-pricing.sh` asserts the API side, and Console →
  Operations → Service Rates shows "Bike/Motorbike/Car Delivery".
- `verify-pricing.sh` covers: minimum-fare floor (500 m forced distance +
  the short natural route), distance scaling (2000 m forced distance +
  medium vs short natural routes), and strict bike < motorbike < car
  ordering on the medium route.
- This document is the M3.2 contract.
