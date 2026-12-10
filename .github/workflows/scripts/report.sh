# scripts/report.sh  (optional — skip this file and the HUB_* secrets if unused)
#!/usr/bin/env bash
set -euo pipefail
lane="${1:?lane required}"
ad="${2:-}"
ts="${3:-}"
host="${4:-$(hostname)}"
: "${HUB_URL:?HUB_URL required}"

python3 - "$lane" "$ad" "$ts" "$host" "$HUB_URL" "${HUB_TOKEN:-}" <<'PY'
import json, sys, urllib.request
lane, ad, ts, host, url, token = sys.argv[1:7]
body = json.dumps({"lane": lane, "anydesk_id": ad, "tailscale_ip": ts,
                   "host": host, "source": "report.sh"}).encode()
headers = {"Content-Type": "application/json"}
if token:
    headers["Authorization"] = f"Bearer {token}"
req = urllib.request.Request(url.rstrip("/") + "/report", data=body,
                             method="POST", headers=headers)
with urllib.request.urlopen(req, timeout=10) as r:
    print(r.status, r.read().decode())
PY
