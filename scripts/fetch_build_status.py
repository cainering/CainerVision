"""Print processing state and Internal group availability for CainerVision 1.0 (4). Never prints credentials."""
import base64, json, os, time, urllib.parse, urllib.request, urllib.error
import jwt

BUNDLE = "com.cainering.CainerVision"
TARGET_BUILD = "6"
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
        body = e.read().decode()[:800]
        print(f"HTTP {e.code} for {path}: {body}")
        return None

apps = get("/v1/apps", **{"filter[bundleId]": BUNDLE})
app_id = apps["data"][0]["id"]

builds = get("/v1/builds", **{
    "filter[app]": app_id,
    "filter[version]": TARGET_BUILD,
    "include": "buildBetaDetail,betaGroups,preReleaseVersion",
    "limit": 10,
})
if not builds or not builds.get("data"):
    # fallback: list recent and find version 4
    builds = get("/v1/builds", **{
        "filter[app]": app_id,
        "sort": "-uploadedDate",
        "include": "buildBetaDetail,betaGroups,preReleaseVersion",
        "limit": 10,
    })

included = {item["id"]: item for item in (builds or {}).get("included", [])}

def attr(rel, key, field):
    rid = ((rel.get("data") or {}) if isinstance(rel.get("data"), dict) else None)
    if not rid:
        return None
    item = included.get(rid["id"])
    return (item or {}).get("attributes", {}).get(field)

found = False
for b in (builds or {}).get("data", []):
    a = b["attributes"]
    if str(a.get("version")) != TARGET_BUILD:
        continue
    found = True
    rel = b.get("relationships", {})
    pre = attr(rel.get("preReleaseVersion", {}), "preReleaseVersion", "version")
    beta = None
    detail_ref = (rel.get("buildBetaDetail") or {}).get("data")
    if detail_ref:
        beta = included.get(detail_ref["id"], {}).get("attributes", {})
    groups = []
    for gref in (rel.get("betaGroups") or {}).get("data") or []:
        g = included.get(gref["id"], {})
        groups.append(g.get("attributes", {}).get("name") or gref["id"])
    # also fetch groups directly in case include was incomplete
    if not groups:
        gjson = get(f"/v1/builds/{b['id']}/betaGroups")
        for g in (gjson or {}).get("data", []):
            groups.append(g.get("attributes", {}).get("name") or g["id"])
    if beta is None:
        djson = get(f"/v1/builds/{b['id']}/buildBetaDetail")
        if djson and djson.get("data"):
            beta = djson["data"].get("attributes", {})
    internal = (beta or {}).get("internalBuildState")
    external = (beta or {}).get("externalBuildState")
    print(f"marketing={pre or 'unknown'} build={a.get('version')} processingState={a.get('processingState')} uploaded={a.get('uploadedDate')} expired={a.get('expired')} internalBuildState={internal} externalBuildState={external} betaGroups={groups}")
    # list all internal groups on the app for context
    app_groups = get(f"/v1/apps/{app_id}/betaGroups", **{"filter[isInternalGroup]": "true", "limit": 20})
    names = [g["attributes"].get("name") for g in (app_groups or {}).get("data", [])]
    print(f"appInternalGroups={names}")
    break

if not found:
    print("Build 4 was not found.")
    for b in (builds or {}).get("data", []):
        a = b["attributes"]
        print("seen", a.get("version"), a.get("processingState"), a.get("uploadedDate"))
