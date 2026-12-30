#!/usr/bin/env bash
# Give a build that is already on TestFlight to the external testers, and send it to Apple's beta review.
#
#   ios/external.sh <build number> ["What to test" text]
#
# Use the build that `LENS_PUBLIC=1 ./ios/upload.sh` printed. It needs an App Store Connect API key, which
# you make once (Users and Access, Integrations, App Store Connect API; the role App Manager is enough).
# Put the key file on the Mac as ~/.appstoreconnect/private_keys/AuthKey_<key id>.p8 and these in local.env:
#
#   ASC_KEY_ID=...            the key id
#   ASC_ISSUER_ID=...         the issuer id, from the same page
#   LENS_EXTERNAL_GROUP=...   the name of the external group; not needed if there is only one
#
# The key never leaves the Mac. Nothing here submits the app for App Store review.
set -euo pipefail
cd "$(dirname "$0")"
[ -f ../local.env ] && . ../local.env
[ $# -ge 1 ] || { echo "Usage: ios/external.sh <build number> [what to test]" >&2; exit 2; }
: "${ASC_KEY_ID:?Set ASC_KEY_ID in local.env}" "${ASC_ISSUER_ID:?Set ASC_ISSUER_ID in local.env}"
MAC="${LENS_MAC_HOST:-mac}"
ssh -o BatchMode=yes "$MAC" "ASC_KEY_ID=$(printf %q "$ASC_KEY_ID") ASC_ISSUER_ID=$(printf %q "$ASC_ISSUER_ID") \
  GROUP=$(printf %q "${LENS_EXTERNAL_GROUP:-}") BUILD=$(printf %q "$1") NOTES=$(printf %q "${2:-}") python3 -" <<'PY'
import base64, json, os, subprocess, sys, time, urllib.error, urllib.request

key = os.path.expanduser("~/.appstoreconnect/private_keys/AuthKey_%s.p8" % os.environ["ASC_KEY_ID"])
if not os.path.exists(key):
    sys.exit("The key file is not on the Mac: ~/.appstoreconnect/private_keys/AuthKey_<key id>.p8")

def b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()

def token():
    head = b64(json.dumps({"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}).encode())
    now = int(time.time())
    body = b64(json.dumps({"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"}).encode())
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key], input=(head + "." + body).encode(), capture_output=True, check=True).stdout
    # openssl gives the two numbers wrapped (DER); the token wants them as 32 bytes each.
    at = 4 if der[1] < 0x80 else 5
    r = der[at:at + der[at - 1]]
    at += len(r) + 2
    s = der[at:at + der[at - 1]]
    return head + "." + body + "." + b64(r[-32:].rjust(32, b"\0") + s[-32:].rjust(32, b"\0"))

def call(method, path, data=None, fine=()):
    ask = urllib.request.Request("https://api.appstoreconnect.apple.com" + path, method=method,
                                 data=None if data is None else json.dumps(data).encode(),
                                 headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(ask, timeout=60) as answer:
            text = answer.read()
            return json.loads(text) if text else {}
    except urllib.error.HTTPError as problem:
        if problem.code in fine:
            return None
        words = problem.read().decode(errors="replace")
        try:
            words = "; ".join(e.get("detail", e.get("title", "")) for e in json.loads(words)["errors"])
        except Exception:
            pass
        sys.exit("Apple said %d to %s %s: %s" % (problem.code, method, path.split("?")[0], words))

number = os.environ["BUILD"]
build = None
for _ in range(60):   # Apple needs some minutes to process a new upload.
    found = call("GET", "/v1/builds?filter[version]=%s&include=app&limit=5" % number)["data"]
    if len(found) > 1:
        sys.exit("More than one app has a build %s." % number)
    if found and found[0]["attributes"]["processingState"] == "VALID":
        build = found[0]
        break
    if found and found[0]["attributes"]["processingState"] in ("FAILED", "INVALID"):
        sys.exit("Apple could not process build %s." % number)
    print("Build %s is %s. Waiting." % (number, found[0]["attributes"]["processingState"].lower() if found else "not there yet"), flush=True)
    time.sleep(30)
if build is None:
    sys.exit("Build %s was not ready after 30 minutes. Run this again later." % number)
app = build["relationships"]["app"]["data"]["id"]

if build["attributes"].get("usesNonExemptEncryption") is None:
    call("PATCH", "/v1/builds/" + build["id"], {"data": {"type": "builds", "id": build["id"], "attributes": {"usesNonExemptEncryption": False}}})

groups = [g for g in call("GET", "/v1/apps/%s/betaGroups?limit=50" % app)["data"] if not g["attributes"]["isInternalGroup"]]
wanted = os.environ["GROUP"]
if wanted:
    groups = [g for g in groups if g["attributes"]["name"] == wanted]
if len(groups) != 1:
    sys.exit("Found %d external groups%s. Set LENS_EXTERNAL_GROUP in local.env to the name of one." % (len(groups), " with that name" if wanted else ""))
group = groups[0]

notes = os.environ["NOTES"]
if notes:
    have = call("GET", "/v1/builds/%s/betaBuildLocalizations" % build["id"])["data"]
    if have:
        call("PATCH", "/v1/betaBuildLocalizations/" + have[0]["id"], {"data": {"type": "betaBuildLocalizations", "id": have[0]["id"], "attributes": {"whatsNew": notes}}})
    else:
        call("POST", "/v1/betaBuildLocalizations", {"data": {"type": "betaBuildLocalizations", "attributes": {"locale": "en-US", "whatsNew": notes},
             "relationships": {"build": {"data": {"type": "builds", "id": build["id"]}}}}})

call("POST", "/v1/betaGroups/%s/relationships/builds" % group["id"], {"data": [{"type": "builds", "id": build["id"]}]})
print("Build %s is in the group \"%s\"." % (number, group["attributes"]["name"]))
# 409 or 422: it is in review already, or Apple needs no review for it.
sent = call("POST", "/v1/betaAppReviewSubmissions", {"data": {"type": "betaAppReviewSubmissions",
            "relationships": {"build": {"data": {"type": "builds", "id": build["id"]}}}}}, fine=(409, 422))
print("Sent to Apple's beta review." if sent is not None else "Apple has it in review already, or asks for no review.")
PY
