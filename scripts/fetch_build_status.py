"""Compare CainerVision builds 5 and 6 and fix group or export-compliance gaps. Never prints credentials."""
import base64, json, os, time, urllib.parse, urllib.request, urllib.error
import jwt

BUNDLE = "com.cainering.CainerVision"
WANTED = {"16", "17"}
OWNER_EMAIL = "cainering@gmail.com"
key_id = os.environ["ASC_KEY_ID"].strip()
issuer = os.environ["ASC_ISSUER_ID"].strip()
raw = os.environ["ASC_KEY_P8"].strip()
pem = raw if "PRIVATE KEY" in raw else base64.b64decode(raw).decode()

def token():
    now = int(time.time())
    return jwt.encode({"iss": issuer, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"},
                      pem, algorithm="ES256", headers={"kid": key_id})

def request(method, path, body=None, **params):
    url = "https://api.appstoreconnect.apple.com" + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    data = None if body is None else json.dumps(body).encode()
    headers = {"Authorization": "Bearer " + token(), "Content-Type": "application/json"}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw_body = r.read()
            return r.status, json.loads(raw_body) if raw_body else {}
    except urllib.error.HTTPError as e:
        text = e.read().decode()[:1200]
        print(f"HTTP {e.code} {method} {path}: {text}")
        return e.code, None

def get(path, **params):
    _, data = request("GET", path, **params)
    return data

SKIP_ATTR = {"iconAssetToken", "uploadOperations", "lsMinimumSystemVersion"}

def compact(attrs):
    out = {}
    for k, v in (attrs or {}).items():
        if k in SKIP_ATTR:
            continue
        out[k] = v
    return out

apps = get("/v1/apps", **{"filter[bundleId]": BUNDLE})
app_id = apps["data"][0]["id"]
print("app id:", app_id)

builds = get("/v1/builds", **{
    "filter[app]": app_id,
    "sort": "-uploadedDate",
    "include": "buildBetaDetail,betaGroups,preReleaseVersion",
    "limit": 10,
}) or {}
included = {item["id"]: item for item in builds.get("included", [])}

# All beta groups on the app
groups_json = get(f"/v1/apps/{app_id}/betaGroups", limit=50)
if groups_json is None:
    groups_json = get("/v1/betaGroups", **{"filter[app]": app_id, "limit": 50}) or {"data": []}
print("app beta groups:")
group_by_name = {}
for g in groups_json.get("data", []):
    a = g["attributes"]
    print(f"  group {g['id']} name={a.get('name')} internal={a.get('isInternalGroup')} publicLink={a.get('publicLinkEnabled')}")
    group_by_name[a.get("name")] = g
    testers = get(f"/v1/betaGroups/{g['id']}/betaTesters", limit=50)
    if testers:
        for t in testers.get("data", []):
            ta = t["attributes"]
            email = (ta.get("email") or "").lower()
            flag = " OWNER" if email == OWNER_EMAIL else ""
            print(f"    tester {ta.get('email')} {ta.get('firstName')} {ta.get('lastName')} invite={ta.get('inviteType')} state={ta.get('state')}{flag}")
    users = get(f"/v1/betaGroups/{g['id']}/betaTesters", **{"limit": 50})

# App-level testers
app_testers = get(f"/v1/apps/{app_id}/betaTesters", limit=50)
if app_testers:
    print("app testers:")
    for t in app_testers.get("data", []):
        ta = t["attributes"]
        email = (ta.get("email") or "").lower()
        flag = " OWNER" if email == OWNER_EMAIL else ""
        print(f"  {ta.get('email')} invite={ta.get('inviteType')} state={ta.get('state')}{flag}")

found = {}
for b in builds.get("data", []):
    a = b["attributes"]
    ver = str(a.get("version"))
    if ver not in WANTED:
        continue
    rel = b.get("relationships", {})
    pre = None
    pre_ref = (rel.get("preReleaseVersion") or {}).get("data")
    if pre_ref:
        pre = (included.get(pre_ref["id"]) or {}).get("attributes", {}).get("version")
    beta = {}
    detail_ref = (rel.get("buildBetaDetail") or {}).get("data")
    if detail_ref:
        beta = (included.get(detail_ref["id"]) or {}).get("attributes", {}) or {}
    if not beta:
        djson = get(f"/v1/builds/{b['id']}/buildBetaDetail")
        if djson and djson.get("data"):
            beta = djson["data"].get("attributes", {}) or {}
    groups = []
    group_ids = []
    for gref in (rel.get("betaGroups") or {}).get("data") or []:
        g = included.get(gref["id"], {})
        groups.append((g.get("attributes") or {}).get("name") or gref["id"])
        group_ids.append(gref["id"])
    if not groups:
        gjson = get(f"/v1/builds/{b['id']}/betaGroups") or {"data": []}
        for g in gjson.get("data", []):
            groups.append(g.get("attributes", {}).get("name") or g["id"])
            group_ids.append(g["id"])
    review = get(f"/v1/builds/{b['id']}/betaAppReviewSubmission")
    review_state = None
    if review and review.get("data"):
        review_state = review["data"].get("attributes", {}).get("betaReviewState")
    indiv = get(f"/v1/builds/{b['id']}/individualTesters") or {"data": []}
    indiv_emails = []
    for t in indiv.get("data", []):
        ta = t.get("attributes") or {}
        indiv_emails.append(ta.get("email"))
    print(f"=== 1.0 ({ver}) id={b['id']}")
    print("  attributes:", compact(a))
    print("  marketing:", pre)
    print("  internalBuildState:", beta.get("internalBuildState"), "externalBuildState:", beta.get("externalBuildState"), "autoNotify:", beta.get("autoNotifyEnabled"))
    print("  betaGroups:", groups)
    print("  betaReviewState:", review_state)
    print("  individualTesters:", indiv_emails)
    found[ver] = {"id": b["id"], "attrs": a, "beta": beta, "groups": groups, "group_ids": group_ids, "review": review_state}

internal = group_by_name.get("CainerVision Internal")
for ver in sorted(WANTED, key=lambda x: int(x) if str(x).isdigit() else 0):
    build = found.get(ver)
    if not build:
        print(f"Build {ver} was not found.")
        continue
    changed = False
    enc = build["attrs"].get("usesNonExemptEncryption")
    state = (build["beta"] or {}).get("internalBuildState")
    if enc is None or state == "MISSING_EXPORT_COMPLIANCE":
        print(f"FIX: set usesNonExemptEncryption=false on build {ver}")
        status, _ = request("PATCH", f"/v1/builds/{build['id']}", {
            "data": {"type": "builds", "id": build["id"], "attributes": {"usesNonExemptEncryption": False}}
        })
        print("  PATCH result:", status)
        changed = True
    if internal and internal["id"] not in build["group_ids"] and "CainerVision Internal" not in build["groups"]:
        print(f"FIX: attach build {ver} to CainerVision Internal")
        status, _ = request("POST", f"/v1/betaGroups/{internal['id']}/relationships/builds", {
            "data": [{"type": "builds", "id": build["id"]}]
        })
        print("  POST result:", status)
        changed = True
    if changed:
        time.sleep(3)
        djson = get(f"/v1/builds/{build['id']}/buildBetaDetail")
        bjson = get(f"/v1/builds/{build['id']}")
        gjson = get(f"/v1/builds/{build['id']}/betaGroups") or {"data": []}
        attrs = (bjson or {}).get("data", {}).get("attributes", {})
        beta = (djson or {}).get("data", {}).get("attributes", {}) if djson and djson.get("data") else {}
        names = [g.get("attributes", {}).get("name") for g in gjson.get("data", [])]
        print(f"AFTER FIX {ver}: processingState=", attrs.get("processingState"), "expired=", attrs.get("expired"),
              "usesNonExemptEncryption=", attrs.get("usesNonExemptEncryption"),
              "internalBuildState=", beta.get("internalBuildState"), "externalBuildState=", beta.get("externalBuildState"),
              "betaGroups=", names)
    else:
        print(f"No fix applied; build {ver} already has encryption set and is in the expected group, or the group was not found.")
