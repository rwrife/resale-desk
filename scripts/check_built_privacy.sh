#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 1 ] || [ ! -d "$1" ]; then
  echo "Usage: $0 path/to/ResaleDesk.app" >&2
  exit 2
fi

app="$1"
binary="$app/ResaleDesk"
plist="$app/Info.plist"
[ -f "$binary" ] || { echo "Built app executable not found: $binary" >&2; exit 1; }
[ -f "$plist" ] || { echo "Built Info.plist not found: $plist" >&2; exit 1; }

python3 - "$plist" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as stream:
    info = plistlib.load(stream)

for key in ("NSUserTrackingUsageDescription", "SKAdNetworkItems", "GADApplicationIdentifier"):
    if key in info:
        raise SystemExit(f"Privacy gate failed: prohibited Info.plist key {key}")

transport = info.get("NSAppTransportSecurity", {})
if any(transport.get(key) for key in ("NSAllowsArbitraryLoads", "NSAllowsArbitraryLoadsInWebContent", "NSAllowsLocalNetworking", "NSExceptionDomains")):
    raise SystemExit("Privacy gate failed: Info.plist enables transport exceptions")
print("Built Info.plist privacy check: PASS")
PY

symbols=$(nm -u "$binary")
if printf '%s\n' "$symbols" | grep -Ei 'NSURLSession|CFNetwork|NWConnection|NWListener|NWBrowser|NetService|(^|[^[:alnum:]])(socket|connect|sendto|recvfrom)([^[:alnum:]]|$)|GAD[A-Z]|GoogleMobileAds|FIRAnalytics|FirebaseAnalytics|AppsFlyer|Amplitude|Mixpanel|Adjust|SKAdNetwork'; then
  echo "Privacy gate failed: prohibited network, analytics, or advertising symbol found" >&2
  exit 1
fi
echo "Built binary symbol check: PASS"

if command -v codesign >/dev/null 2>&1 && codesign -d --entitlements :- "$app" > /tmp/resale-desk-entitlements.plist 2>/dev/null; then
  if grep -Eiq 'com\.apple\.(security\.network|developer\.(icloud|networking|associated-domains))|aps-environment' /tmp/resale-desk-entitlements.plist; then
    echo "Privacy gate failed: prohibited network-capable entitlement found" >&2
    rm -f /tmp/resale-desk-entitlements.plist
    exit 1
  fi
  rm -f /tmp/resale-desk-entitlements.plist
fi
echo "Built entitlement check: PASS"
