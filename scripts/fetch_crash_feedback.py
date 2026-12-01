"""Prints recent TestFlight crash submissions for CainerVision. Never prints credentials."""
import base64, json, os, sys, time, urllib.parse, urllib.request, urllib.error
import jwt

BUNDLE = "com.cainering.CainerVision"
key_id = os.environ["ASC_KEY_ID"].strip()
issuer = os.environ["ASC_ISSUER_ID"].strip()
raw = os.environ["ASC_KEY_P8"].strip()
pem = raw if "PRIVATE KEY" in raw else base64.b64decode(raw).decode()

def token():
    now = int(time.time())
    return jwt.encode({"iss": issuer, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"},
                      pem, algorithm="ES256", headers={"kid": key_id})

def get(path, **params):
    url = "https://api.appstoreconnect.apple.com" + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"Authorization": "Bearer " + token()})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        body = e.read().decode()[:600]
        print(f"HTTP {e.code} for {path}: {body}")
        return None

apps = get("/v1/apps", **{"filter[bundleId]": BUNDLE})
app_id = apps["data"][0]["id"]
print("app id:", app_id)

builds = get("/v1/builds", **{"filter[app]": app_id, "sort": "-uploadedDate", "limit": 5})
for b in (builds or {}).get("data", []):
    a = b["attributes"]
    print("build", a.get("version"), a.get("uploadedDate"), a.get("processingState"))

subs = get(f"/v1/apps/{app_id}/betaFeedbackCrashSubmissions", limit=10, sort="-createdDate")
if subs is None:
    sys.exit(0)
print("crash submissions:", len(subs["data"]))
for s in subs["data"]:
    a = s["attributes"]
    print("---", s["id"], a.get("createdDate"), a.get("deviceModel"), a.get("osVersion"), "comment:", a.get("comment"))
    log = get(f"/v1/betaFeedbackCrashSubmissions/{s['id']}/crashLog")
    if log:
        text = log["data"]["attributes"].get("logText") or ""
        lines = text.splitlines()
        print("\n".join(lines[:140]))
