#!/bin/sh
# Computes the PV forecast from the Open-Meteo irradiance forecast (free, no API key) and imports it into
# VictoriaMetrics as pv_forecast_watthours_value (Wh accumulated per local day, timestamps in the future).
#
# For every plane, Open-Meteo returns the global tilted irradiance G (W/m², mean of the last 15 minutes).
# Power = G / 1000 * kWp * PR, capped at the AC limit of the inverter the plane belongs to.
#
# Needs only busybox/coreutils (wget, grep, sed, cut, awk, sort, wc). Run every 15 minutes or less often
# (Open-Meteo allows 10,000 requests per day for non-commercial use, one request per plane and run).
#
# Environment:
#   LATITUDE, LONGITUDE  location of the system, e.g. 48.2 and 16.37
#   PV_PLANES            space-separated planes <tilt>:<azimuth>:<kWp>[:<inverter>], e.g.
#                        "30:0:5.0" or "30:-90:4.2:main 30:90:4.2:main 35:0:0.8:balcony"
#                        tilt: 0 = horizontal, 90 = vertical
#                        azimuth: 0 = south, -90 = east, 90 = west, ±180 = north
#                        (compass bearing minus 180, e.g. 135° → -45, 270° → 90)
#   PV_AC_LIMITS         optional AC limits in W per inverter, e.g. "main:8000 balcony:800";
#                        planes without inverter or limit are not capped
#   PV_PR                optional performance ratio (losses of modules, cables, inverter), default 0.80;
#                        compare the forecast with your actual yield and adjust
#   VM_URL               VictoriaMetrics base URL, default http://victoriametrics:8428
#
# VictoriaMetrics must accept future timestamps: start it with -futureRetention=7d (or more).
set -eu
if [ -z "${PV_PLANES:-}" ] && [ -n "${FORECAST_URL:-}" ]; then
  echo "FORECAST_URL (forecast.solar) is no longer used, set PV_PLANES, LATITUDE and LONGITUDE instead" >&2
  exit 1
fi
: "${PV_PLANES:?PV_PLANES is not set}"
: "${LATITUDE:?LATITUDE is not set}"
: "${LONGITUDE:?LONGITUDE is not set}"
PV_AC_LIMITS="${PV_AC_LIMITS:-}"
PV_PR="${PV_PR:-0.80}"
VM_URL="${VM_URL:-http://victoriametrics:8428}"
tmp="${TMPDIR:-/tmp}"
planes="$tmp/planes.csv"
data="$tmp/import.csv"

: > "$planes"
offset=0
for plane in $PV_PLANES; do
  IFS=: read -r tilt azimuth kwp inverter <<EOF
$plane
EOF
  [ -n "$kwp" ] || { echo "invalid plane '$plane', expected <tilt>:<azimuth>:<kWp>[:<inverter>]" >&2; exit 1; }
  if ! out=$(wget -q -T 30 -O - "https://api.open-meteo.com/v1/forecast?latitude=$LATITUDE&longitude=$LONGITUDE&minutely_15=global_tilted_irradiance&tilt=$tilt&azimuth=$azimuth&forecast_days=3&timezone=auto&timeformat=unixtime&format=csv" 2>&1); then
    # 5xx: Open-Meteo is down, skip this run; the last forecast covers 3 days
    case "$out" in
      *" 5"[0-9][0-9]" "*) echo "Open-Meteo not available ($out), run skipped"; exit 0 ;;
    esac
    echo "Open-Meteo request for plane '$plane' failed: $out" >&2
    exit 1
  fi
  # second line: latitude,longitude,elevation,utc_offset_seconds,... (for the local day boundary)
  offset=$(echo "$out" | sed -n 2p | cut -d, -f4)
  # data rows: <unix time>,<W/m²>
  echo "$out" | grep -E '^[0-9]+,[0-9.]+$' | sed "s/^/${inverter:--},$kwp,/" >> "$planes" \
    || { echo "no irradiance values for plane '$plane': $(echo "$out" | head -c 200)" >&2; exit 1; }
done

# power per time and inverter: sum of G/1000 * kWp * PR (in W), capped at the inverter's AC limit,
# then 15 minute energy (W/4) accumulated per local day → <unix time>,<Wh>
awk -F, -v pr="$PV_PR" -v limits="$PV_AC_LIMITS" '
  BEGIN { n = split(limits, l, " "); for (i = 1; i <= n; i++) { split(l[i], kv, ":"); ac[kv[1]] = kv[2] } }
  { k = $3 SUBSEP $1; p[k] += $4 * $2 * pr }
  END {
    for (k in p) { split(k, x, SUBSEP); w[x[1]] += (x[2] in ac && p[k] > ac[x[2]] + 0) ? ac[x[2]] : p[k] }
    for (t in w) print t "," w[t]
  }' "$planes" \
  | sort -n \
  | awk -F, -v off="$offset" '{
      d = int(($1 + off) / 86400); if (d != day) { day = d; wh = 0 }
      wh += $2 / 4; printf "%d,%.0f\n", $1, wh }' > "$data"
rows=$(wc -l < "$data")
[ "$rows" -gt 0 ] || { echo "no forecast values computed" >&2; exit 1; }

wget -q -T 30 -O - --post-file="$data" \
  "$VM_URL/api/v1/import/csv?format=1:time:unix_s,2:metric:pv_forecast_watthours_value&extra_label=job=pv-forecast"
days=$(awk -F, -v off="$offset" '{ d = int(($1 + off) / 86400); s[d] = $2 }
  END { for (d in s) printf "%d %.1f\n", d, s[d] / 1000 }' "$data" | sort -n | awk '{ printf "%s ", $2 }')
echo "forecast imported: $rows values, kWh per day (today first): $days"
