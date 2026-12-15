"""Check why a build does not show in TestFlight, and fix the safe parts.

Uses the App Store Connect API key (same one EAS uses). Prints build processing state,
TestFlight groups and whether the account's own users are internal testers.
With --fix: puts the newest valid build in the internal group, and adds the account's
admin users (not other team members) as internal testers of that group (TestFlight then emails them an invite).
Emails are printed masked.
"""
import json, os, sys, time, urllib.request, urllib.error
import jwt  # pyjwt

KEY_ID = os.environ["ASC_KEY_ID"]
ISSUER = os.environ["ASC_ISSUER_ID"]
KEY = open(os.environ["ASC_KEY_PATH"]).read()
BUNDLE = os.environ.get("BUNDLE_ID", "com.nyannyn.vrmagic")
FIX = "--fix" in sys.argv
BASE = "https://api.appstoreconnect.apple.com"


def token():
    now = int(time.time())
    return jwt.encode({"iss": ISSUER, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"},
                      KEY, algorithm="ES256", headers={"kid": KEY_ID, "typ": "JWT"})


def call(method, path, body=None):
    req = urllib.request.Request(BASE + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        try:
            err = json.loads(e.read())
        except Exception:
            err = {}
        return e.code, err


def mask(email):
    if not email or "@" not in email:
        return email
    a, b = email.split("@", 1)
    return a[:2] + "***@" + b


def errs(j):
    return "; ".join(f"{e.get('code')}: {e.get('detail')}" for e in j.get("errors", []))


s, apps = call("GET", f"/v1/apps?filter[bundleId]={BUNDLE}")
if s != 200 or not apps.get("data"):
    print("APP NOT FOUND", s, errs(apps)); sys.exit(1)
app = apps["data"][0]
app_id = app["id"]
print("app", app_id, app["attributes"].get("name"))

s, builds = call("GET", f"/v1/builds?filter[app]={app_id}&sort=-uploadedDate&limit=10&include=buildBetaDetail,preReleaseVersion")
inc = {(i["type"], i["id"]): i for i in builds.get("included", [])}
valid = []
print("\n== builds ==")
for b in builds.get("data", []):
    a = b["attributes"]
    det = b["relationships"].get("buildBetaDetail", {}).get("data")
    d = inc.get((det["type"], det["id"]), {}).get("attributes", {}) if det else {}
    pv = b["relationships"].get("preReleaseVersion", {}).get("data")
    ver = inc.get((pv["type"], pv["id"]), {}).get("attributes", {}).get("version") if pv else "?"
    print(f"build {ver} ({a.get('version')}) uploaded {a.get('uploadedDate')} processing={a.get('processingState')} "
          f"expired={a.get('expired')} encryption={a.get('usesNonExemptEncryption')} "
          f"internal={d.get('internalBuildState')} external={d.get('externalBuildState')}")
    if a.get("processingState") == "VALID" and not a.get("expired"):
        valid.append(b)
    if FIX and a.get("processingState") == "VALID" and a.get("usesNonExemptEncryption") is None:
        s2, j2 = call("PATCH", f"/v1/builds/{b['id']}", {"data": {"type": "builds", "id": b["id"],
                                                         "attributes": {"usesNonExemptEncryption": False}}})
        print("  set encryption=false:", s2, errs(j2))

s, groups = call("GET", f"/v1/apps/{app_id}/betaGroups?limit=50")
print("\n== TestFlight groups ==", s, errs(groups))
internal = None
for g in groups.get("data", []):
    a = g["attributes"]
    s3, gb = call("GET", f"/v1/betaGroups/{g['id']}/builds?limit=50")
    s4, gt = call("GET", f"/v1/betaGroups/{g['id']}/betaTesters?limit=200")
    testers = [t["attributes"] for t in gt.get("data", [])]
    print(f"group '{a.get('name')}' internal={a.get('isInternalGroup')} allBuilds={a.get('hasAccessToAllBuilds')} "
          f"builds={len(gb.get('data', []))} testers={[mask(t.get('email')) + ' ' + str(t.get('state')) for t in testers]}")
    if a.get("isInternalGroup") and internal is None:
        internal = (g, {t.get("email", "").lower() for t in testers})

s, users = call("GET", "/v1/users?limit=50")
print("\n== account users ==", s, errs(users))
admins = []
for u in users.get("data", []):
    a = u["attributes"]
    print(f"user {mask(a.get('username'))} roles={a.get('roles')} allApps={a.get('allAppsVisible')}")
    if set(a.get("roles") or []) & {"ACCOUNT_HOLDER", "ADMIN"}:
        admins.append(a)

if not FIX:
    sys.exit(0)

print("\n== fix ==")
if internal is None:
    body = {"data": {"type": "betaGroups", "attributes": {"name": "Team", "isInternalGroup": True,
                                                         "hasAccessToAllBuilds": True},
                     "relationships": {"app": {"data": {"type": "apps", "id": app_id}}}}}
    s, j = call("POST", "/v1/betaGroups", body)
    print("create internal group:", s, errs(j))
    if s in (200, 201):
        internal = (j["data"], set())
if internal is not None:
    g, have = internal
    if not g["attributes"].get("hasAccessToAllBuilds") and valid:
        s, j = call("POST", f"/v1/betaGroups/{g['id']}/relationships/builds",
                    {"data": [{"type": "builds", "id": valid[0]["id"]}]})
        print("add newest build to group:", s, errs(j))
    for a in admins:
        email = (a.get("username") or "").lower()
        if not email or email in have:
            continue
        body = {"data": {"type": "betaTesters",
                         "attributes": {"email": email, "firstName": a.get("firstName") or "", "lastName": a.get("lastName") or ""},
                         "relationships": {"betaGroups": {"data": [{"type": "betaGroups", "id": g["id"]}]}}}}
        s, j = call("POST", "/v1/betaTesters", body)
        print("add tester", mask(email), s, errs(j))
