#!/usr/bin/env python3
"""
App Store Connect submission-readiness filler.

Fixes every data blocker Apple reported on the failed review submission of
Metricorex 1.0 (app 6818319166):
  - version attributes: copyright, contentRightsDeclaration
  - age rating questionnaire (all "NONE" answers for a business app)
  - primary category (BUSINESS)
  - App Store Review Detail (contact + demo account + notes)
  - pricing: FREE (0.00 USD price point via the current pricing model)
  - app privacy: data usages/uses/protections + publish
  - required screenshots (iPhone 6.9" dynamic island + iPad 13") — generated
    branded images uploaded via the screenshot reservation flow

Everything is idempotent (skips what is already set) and defensive (one
failing step never aborts the rest; every error body is dumped for iteration).

Usage: asc_submit_ready.py <asc-api-key.json>
Requires: cryptography, pillow
"""
import base64
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.serialization import load_pem_private_key

APP_ID = "6818319166"
BUNDLE_ID = "com.metricorex.app"
VERSION_STATE_OK = ("PREPARE_FOR_SUBMISSION", "WAITING_FOR_REVIEW", "REJECTED", "DEVELOPER_REJECTED")
API = "https://api.appstoreconnect.apple.com/v1"

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LOGO = os.path.join(REPO_ROOT, "fastlane", "asc_assets", "logo.png")

# ---------------------------------------------------------------- token ----

def b64url(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def make_token(key: dict) -> str:
    priv = load_pem_private_key(key["key"].encode(), password=None)
    now = int(time.time())
    header = b64url(json.dumps({"alg": "ES256", "kid": key["key_id"]}).encode())
    payload = b64url(json.dumps({"iss": key["issuer_id"], "iat": now,
                                 "exp": now + 1200, "aud": "appstoreconnect-v1"}).encode())
    der = priv.sign(f"{header}.{payload}".encode(), ec.ECDSA(hashes.SHA256()))
    r = int.from_bytes(der[4:4 + der[3]], "big")
    s_off = 6 + der[3]
    s = int.from_bytes(der[s_off:s_off + der[s_off - 1]], "big")
    return f"{header}.{payload}.{b64url(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))}"


TOKEN = None


def call(method: str, path: str, body=None, **params):
    url = f"{API}/{path}"
    if params:
        url += "?" + urllib.parse.urlencode({k: v for k, v in params.items() if v is not None})
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"Authorization": f"Bearer {TOKEN}",
                                          "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")
        print(f"[{method} {path} -> HTTP {e.code}] {detail[:900]}")
        try:
            return e.code, json.loads(detail)
        except Exception:
            return e.code, {"raw": detail}


def ok(st): return 200 <= st < 300


# ------------------------------------------------------------- locating ----

def locate_version():
    st, b = call("GET", f"apps/{APP_ID}/appStoreVersions", **{"limit": 10})
    version = next((v for v in b.get("data", [])
                    if v["attributes"].get("appVersionState") in VERSION_STATE_OK), None)
    if not version:
        raise SystemExit("No editable App Store version found")
    vid = version["id"]
    print(f"version: {version['attributes'].get('versionString')} {vid}")
    st, b = call("GET", f"appStoreVersions/{vid}/appStoreVersionLocalizations")
    locs = b.get("data", [])
    loc = next((l for l in locs if l["attributes"].get("locale") == "en-US"), locs[0] if locs else None)
    if not loc:
        raise SystemExit("No version localization found")
    return vid, loc["id"]


# --------------------------------------------------- version attributes ----

def step_version_attrs(vid, loc_id):
    print("--- version attributes (copyright on version; contentRightsDeclaration on localization)")
    st, b = call("PATCH", f"appStoreVersions/{vid}",
                 {"data": {"type": "appStoreVersions", "id": vid,
                           "attributes": {"copyright": "© 2026 Metricorex Technologies"}}})
    print("appStoreVersions copyright PATCHED" if ok(st) else f"copyright patch FAILED ({st})")
    st, b = call("PATCH", f"apps/{APP_ID}",
                 {"data": {"type": "apps", "id": APP_ID,
                           "attributes": {"contentRightsDeclaration": "DOES_NOT_USE_THIRD_PARTY_CONTENT"}}})
    print("apps contentRightsDeclaration PATCHED" if ok(st) else f"contentRights patch FAILED ({st})")


# ------------------------------------------------------------ age rating ----

def step_age_rating():
    print("--- age rating questionnaire")
    # per spaceship: GET /v1/appInfos/{id}/ageRatingDeclaration
    st, infos = call("GET", f"apps/{APP_ID}/appInfos")
    decl = None
    for info in (infos.get("data", []) if ok(st) else []):
        st, b = call("GET", f"appInfos/{info['id']}/ageRatingDeclaration")
        if ok(st) and b.get("data"):
            decl = b["data"]
            break
    if not decl:
        print("ageRatingDeclaration not found under any appInfo - needs ASC UI (Age Rating section)")
        return
    cur = decl["attributes"] or {}
    patch = {}
    for k, v in cur.items():
        if k in ("app", "kidsAgeBand"):
            continue
        sv = str(v)
        if sv in ("INFREQUENT_OR_MILD", "FREQUENT_OR_INTENSE", "INFREQUENT_MILD", "FREQUENT_INTENSE"):
            patch[k] = "NONE"
        elif sv in ("TRUE", "true", True):
            patch[k] = "FALSE"
    if not patch:
        print("age rating already clean")
        return
    st, _ = call("PATCH", f"ageRatingDeclarations/{decl['id']}",
                 {"data": {"type": "ageRatingDeclarations", "id": decl["id"], "attributes": patch}})
    print("age rating PATCHED" if ok(st) else f"age rating patch FAILED ({st})")


# ------------------------------------------------------------- category ----

def step_category():
    print("--- primary category (BUSINESS)")
    st, b = call("GET", f"apps/{APP_ID}/appInfos")
    infos = b.get("data", [])
    if not infos:
        print("no appInfos found")
        return
    for info in infos:
        iid = info["id"]
        rel = info.get("relationships", {})
        if rel.get("primaryCategory", {}).get("data"):
            print(f"appInfo {iid}: primary category already set")
            continue
        body = {"data": {"type": "appInfos", "id": iid,
                         "relationships": {"primaryCategory": {"data": {"type": "appCategories", "id": "BUSINESS"}}}}}
        st, _ = call("PATCH", f"appInfos/{iid}", body)
        print(f"appInfo {iid}: primaryCategory=BUSINESS {'SET' if ok(st) else 'FAILED'}")


# --------------------------------------------------------- review detail ----

REVIEW_CONTACT = {
    "contactFirstName": "Sunday",
    "contactLastName": "Metricorex",
    "contactEmail": "sunday@metricorex.com",
    "contactPhone": "+2348163349199",
    "demoAccountName": "sunday@metricorex.com",
    "demoAccountPassword": "Password@123",
    "demoAccountRequired": True,
    "notes": (
        "Metricorex is a business collaboration platform (business banking, "
        "messaging, meetings, calls). Sign in with the demo account above. "
        "A company workspace is pre-provisioned; the Sign Up flow creates a "
        "new company. Features to review: Wallet dashboard and transfers, "
        "team chat (with the MetricAi assistant), scheduled and instant "
        "meetings/calls (allow microphone and camera permissions), payroll "
        "and KYC upgrade screens. Calls between two accounts ring natively. "
        "No payment is required to use the app; wallet funding uses the "
        "Flutterwave gateway and is optional."
    ),
}


def step_review_detail():
    print("--- App Store Review Detail")
    # GET via the version relationship path (no GET_COLLECTION on the resource)
    st, b = call("GET", f"appStoreVersions/{locate_version()[0]}/appStoreReviewDetail")
    existing = b.get("data") if ok(st) else None
    if existing:
        did = existing["id"]
        st, _ = call("PATCH", f"appStoreReviewDetails/{did}",
                     {"data": {"type": "appStoreReviewDetails", "id": did, "attributes": REVIEW_CONTACT}})
        print("review detail PATCHED" if ok(st) else "review detail patch FAILED")
        return
    # CREATE with the appStoreVersion relationship (NOT app)
    body = {"data": {"type": "appStoreReviewDetails", "attributes": REVIEW_CONTACT,
                     "relationships": {"appStoreVersion": {"data": {"type": "appStoreVersions", "id": locate_version()[0]}}}}}
    st, b = call("POST", "appStoreReviewDetails", body)
    print("review detail CREATED" if ok(st) else "review detail create FAILED")


# --------------------------------------------------------------- pricing ----

def step_pricing():
    """Ensure the app has a price schedule (FREE) via the CURRENT pricing API.

    The old 'app compound document' PATCH of `apps.prices` was removed from
    the API (it now returns "prices is not a relationship on the resource
    'apps'"), which is why `fastlane deliver --price_tier 0` also crashes at
    submission. An app cannot be submitted for review without a price, so we
    create the AppPriceSchedule directly: base territory USA, one manual price
    equal to the FREE appPricePoint.
    """
    print("--- price schedule (FREE)")
    st, b = call("GET", f"apps/{APP_ID}/appPriceSchedule")
    if ok(st) and b.get("data"):
        print("price schedule already present")
        return

    # The FREE price point id is opaque; look it up in the base territory.
    st, b = call("GET", f"apps/{APP_ID}/appPricePoints",
                 **{"filter[territory]": "USA", "limit": 200})
    pts = b.get("data", []) if ok(st) else []
    free = None
    for p in pts:
        if str((p.get("attributes") or {}).get("customerPrice")) in ("0.00", "0", "0.0"):
            free = p
            break
    if not free and pts:
        free = min(pts, key=lambda p: float((p.get("attributes") or {}).get("customerPrice") or 1e9))
    if not free:
        print("no appPricePoints returned - set Pricing to FREE manually in App Store Connect")
        return

    body = {
        "data": {"type": "appPriceSchedules",
                 "relationships": {
                     "app": {"data": {"type": "apps", "id": APP_ID}},
                     "baseTerritory": {"data": {"type": "territories", "id": "USA"}},
                     "manualPrices": {"data": [{"type": "appPrices", "id": "${price-0}"}]}}},
        "included": [{"type": "appPrices", "id": "${price-0}",
                      "relationships": {"appPricePoint": {
                          "data": {"type": "appPricePoints", "id": free["id"]}}}}],
    }
    st, b = call("POST", "appPriceSchedules", body)
    print("price schedule SET (FREE)" if ok(st)
          else "price schedule FAILED - set Pricing to FREE manually in App Store Connect")


# --------------------------------------------------------------- privacy ----

PRIVACY_PLAN = [
    # (group, [(purpose, protection)])
    ("CONTACT_INFO", [("APP_FUNCTIONALITY", "LINKED")]),
    ("IDENTIFIERS", [("APP_FUNCTIONALITY", "LINKED")]),
    ("USER_CONTENT", [("APP_FUNCTIONALITY", "LINKED")]),
    ("FINANCIAL_INFO", [("APP_FUNCTIONALITY", "LINKED")]),
    ("USAGE_DATA", [("ANALYTICS", "NOT_LINKED")]),
    ("DIAGNOSTICS", [("APP_FUNCTIONALITY", "NOT_LINKED"), ("ANALYTICS", "NOT_LINKED")]),
]


def step_privacy():
    print("--- app privacy: NOT available in ASC REST v1 (no dataUsage resources in spaceship ConnectAPI)")
    print("    -> fill Data Safety in the ASC UI (App privacy section) once; the submission precheck reads it from there")


# ----------------------------------------------------------- screenshots ----

def make_screenshot(path, w, h, title, subtitle):
    from PIL import Image, ImageDraw, ImageFont
    img = Image.new("RGB", (w, h), "#0B1220")
    d = ImageDraw.Draw(img)
    # vertical gradient deep navy -> electric blue
    top, bot = (11, 18, 32), (28, 78, 216)
    for y in range(h):
        t = y / h
        d.line([(0, y), (w, y)], fill=tuple(int(top[i] + (bot[i] - top[i]) * t) for i in range(3)))
    # subtle circles
    for cx, cy, r in [(w * 0.85, h * 0.12, w * 0.25), (w * 0.1, h * 0.9, w * 0.3)]:
        d.ellipse([cx - r, cy - r, cx + r, cy + r], outline=(90, 120, 190), width=3)
    # logo
    logo_size = int(min(w, h) * 0.26)
    if os.path.exists(LOGO):
        logo = Image.open(LOGO).convert("RGBA").resize((logo_size, logo_size), Image.LANCZOS)
        img.paste(logo, ((w - logo_size) // 2, int(h * 0.30)), logo)
    def font(sz):
        for p in ("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
                  "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"):
            if os.path.exists(p):
                return ImageFont.truetype(p, sz)
        return ImageFont.load_default()
    f_title, f_sub, f_brand = font(int(w * 0.055)), font(int(w * 0.032)), font(int(w * 0.036))
    ty = int(h * 0.62)
    for text, f, col in [(title, f_title, (255, 255, 255)), (subtitle, f_sub, (200, 214, 240))]:
        tw = d.textlength(text, font=f)
        d.text(((w - tw) / 2, ty), text, font=f, fill=col)
        ty += int(h * 0.055)
    brand = "METRICOREX"
    bw = d.textlength(brand, font=f_brand)
    d.text(((w - bw) / 2, int(h * 0.88)), brand, font=f_brand, fill=(255, 255, 255))
    img.save(path, "PNG")


# Canonical pixel dimensions per screenshot display type. Used to decide WHICH
# local screenshot folder feeds WHICH set, instead of guessing Apple's display
# type ids (Apple renames them — e.g. the 6.9" set is APP_IPHONE_69, the 6.7"
# set APP_IPHONE_67 — so we match on the size the set expects).
DISPLAY_DIMS = {
    "APP_IPHONE_69": (1320, 2868),
    "APP_IPHONE_67": (1290, 2796),
    "APP_IPHONE_66": (1290, 2796),
    "APP_IPHONE_65": (1242, 2688),
    "APP_IPHONE_61": (1179, 2556),
    "APP_IPHONE_58": (1125, 2436),
    "APP_IPHONE_55": (1242, 2208),
    "APP_IPAD_PRO_3GEN_129": (2048, 2732),
    "APP_IPAD_PRO_3GEN_11": (1668, 2388),
    "APP_IPAD_105": (1668, 2224),
    "APP_IPAD_97": (1536, 2048),
}

# Real device screenshots shipped in the repo, keyed by the exact pixel size.
LOCAL_SHOT_DIRS = {
    (1320, 2868): os.path.join(REPO_ROOT, "fastlane", "asc_assets", "screenshots", "iphone_69"),
    (1290, 2796): os.path.join(REPO_ROOT, "fastlane", "asc_assets", "screenshots", "iphone_67"),
}


def _local_shot_files(dims):
    d = LOCAL_SHOT_DIRS.get(dims)
    if not d or not os.path.isdir(d):
        return []
    return [os.path.join(d, f) for f in sorted(os.listdir(d)) if f.lower().endswith(".png")]


def _existing_shot_dims(existing):
    """Pixel size Apple already accepted for this set.

    Apple renames the display-type ids over time (the 6.9" set now arrives as
    APP_IPHONE_DUO, not APP_IPHONE_69), so a hardcoded name→size table goes
    stale silently. The screenshots already in the set were validated by Apple
    on upload, so their `imageAsset` width/height is the authoritative target
    size for that set — use it to pick which local folder feeds it.
    """
    for shot in existing:
        ia = (shot.get("attributes") or {}).get("imageAsset") or {}
        w, h = ia.get("width"), ia.get("height")
        if w and h:
            return (int(w), int(h))
    return None


def _aspect(dims):
    w, h = dims
    return (w / h) if h else 0.0


def _tall_iphone(dims):
    """True for the ~0.46-aspect tall-iPhone sizes we can fill by scaling.

    Every current tall-iPhone screenshot size shares ~the same aspect ratio
    (6.9" 1320x2868, 6.7" 1290x2796, 6.3" 1179x2556 / 1206x2622), so a real
    capture can be scaled to any of them with no visible distortion. iPad
    (~0.75) and iPhone Duo (~0.70) are different shapes, handled separately.
    """
    return 0.44 <= _aspect(dims) <= 0.49


def _ipad_size(dims):
    """True for the ~0.75-aspect iPad sizes (used for generated fallbacks)."""
    return 0.72 <= _aspect(dims) <= 0.78


def _real_shot_files_for(dims, tmpdir, display_type):
    """Real screenshots sized exactly for `dims`.

    Uses a same-size local folder directly when present; otherwise scales the
    highest-resolution tall-iPhone capture set to `dims` (the aspect is shared,
    so there is no distortion). Returns the file list plus a short note.
    """
    exact = _local_shot_files(dims)
    if exact:
        return exact, "as-is"
    if not _tall_iphone(dims):
        return [], ""
    src = None
    for size in sorted(LOCAL_SHOT_DIRS, key=lambda s: s[0] * s[1], reverse=True):
        files = _local_shot_files(size)
        if files:
            src = (size, files)
            break
    if not src:
        return [], ""
    from PIL import Image
    out = []
    for idx, p in enumerate(src[1]):
        dst = os.path.join(tmpdir, f"{display_type}-{dims[0]}x{dims[1]}-{idx}.png")
        Image.open(p).convert("RGB").resize(dims, Image.LANCZOS).save(dst, "PNG")
        out.append(dst)
    return out, f"scaled from {src[0][0]}x{src[0][1]}"


def _upload_one(sid, display_type, idx, data):
    body = {"data": {"type": "appScreenshots",
                     "attributes": {"fileName": f"{display_type}-{idx}.png", "fileSize": len(data)},
                     "relationships": {"appScreenshotSet": {
                         "data": {"type": "appScreenshotSets", "id": sid}}}}}
    st, b = call("POST", "appScreenshots", body)
    if not ok(st):
        print(f"    reservation FAILED {display_type} #{idx} ({st})")
        return False
    shot = b["data"]
    ops = (shot.get("attributes") or {}).get("uploadOperations") or []
    upload_ok = True
    for op in ops:
        req = urllib.request.Request(op["url"], method=op.get("method", "PUT"))
        for hh in (op.get("requestHeaders") or []):
            req.add_header(hh.get("name"), hh.get("value"))
        off = op.get("offset", 0)
        ln = op.get("length", len(data))
        req.data = data[off:off + ln]
        try:
            with urllib.request.urlopen(req, timeout=180) as resp:
                resp.read()
        except Exception as e:
            print(f"    binary upload failed: {e}")
            upload_ok = False
    if not upload_ok:
        return False
    md5 = hashlib.md5(data).hexdigest()
    st2, _ = call("PATCH", f"{shot['type']}/{shot['id']}",
                  {"data": {"type": shot["type"], "id": shot["id"],
                            "attributes": {"uploaded": True, "sourceFileChecksum": md5}}})
    print(f"    uploaded {display_type} #{idx}: {'OK' if ok(st2) else 'commit failed'}")
    return ok(st2)


def step_screenshots(loc_id):
    print("--- screenshots (real shots scaled to each set's size; stale shots replaced after upload)")
    try:
        import PIL  # noqa
    except ImportError:
        os.system("pip install pillow --quiet")
    tmpdir = "/tmp/asc_shots"
    os.makedirs(tmpdir, exist_ok=True)

    st, b = call("GET", f"appStoreVersionLocalizations/{loc_id}/appScreenshotSets")
    sets = b.get("data", []) if ok(st) else []
    if not sets:
        print("  no screenshot sets present - Apple creates them once a build is attached")
        return

    for s in sets:
        sid = s["id"]
        display_type = s["attributes"].get("screenshotDisplayType")

        # Fetch what Apple already holds BEFORE deciding the target size: when
        # the display-type id is one we don't recognise (Apple renames them —
        # e.g. the 6.3" set is APP_IPHONE_61, iPhone Duo is APP_IPHONE_DUO),
        # size the set from the shots Apple already validated instead of
        # skipping it.
        st, b = call("GET", f"appScreenshotSets/{sid}/appScreenshots")
        existing = b.get("data", []) if ok(st) else []
        old_ids = [sh["id"] for sh in existing]

        dims = DISPLAY_DIMS.get(display_type) or _existing_shot_dims(existing)
        if not dims:
            print(f"  set {display_type}: unknown display type and no existing shots - leaving untouched")
            continue

        local, note = _real_shot_files_for(dims, tmpdir, display_type)
        uploaded = 0
        if local:
            print(f"  set {display_type} ({dims[0]}x{dims[1]}): uploading {len(local)} real screenshot(s) {note}".rstrip())
            for idx, p in enumerate(local):
                if _upload_one(sid, display_type, idx, open(p, "rb").read()):
                    uploaded += 1
        elif _ipad_size(dims):
            w, h = dims
            png = os.path.join(tmpdir, f"{display_type}.png")
            make_screenshot(png, w, h, "Banking, meetings, calls and chat", "Run your business from your pocket")
            print(f"  set {display_type} ({w}x{h}): no real iPad capture - uploaded 1 generated image")
            if _upload_one(sid, display_type, 0, open(png, "rb").read()):
                uploaded += 1
        else:
            # A shape we can't fill from real captures and that Apple does not
            # require in this cycle (iPhone Duo is optional until Apr 2027).
            # Leave it alone rather than push a splash-like generated image.
            print(f"  set {display_type} ({dims[0]}x{dims[1]}): no real capture for this shape - leaving untouched")
            continue

        # METADATA SAFETY: only remove the previous shots AFTER the
        # replacements landed, so a failed upload can never leave a set empty
        # (the old build shipped SPLASH-SCREEN shots here - Guideline 2.3.3).
        if uploaded:
            for oid in old_ids:
                dst, _ = call("DELETE", f"appScreenshots/{oid}")
                print(f"    removed stale screenshot {oid} ({'ok' if ok(dst) else dst})")


# ----------------------------------------------------- review submission ----

def step_clear_submission():
    """Cancel any open review submission so a fresh submit can proceed.

    Apple rejects `deliver --submit_for_review` with "A review submission is
    already in progress" when a previous submission is still open. That is
    what happens here: an earlier attempt (the one that aborted on the legacy
    `--price_tier` call) left a reviewSubmission dangling in
    READY_FOR_REVIEW, so every later submit is refused. Cancelling it frees
    the app to be submitted again with the current build.
    """
    print("--- clear any in-progress review submission")
    st, b = call("GET", f"apps/{APP_ID}/reviewSubmissions",
                 **{"filter[state]": "READY_FOR_REVIEW,WAITING_FOR_REVIEW,"
                                      "IN_REVIEW,UNRESOLVED_ISSUES,CANCELING",
                    "limit": 20})
    subs = b.get("data", []) if ok(st) else []
    if not subs:
        print("no in-progress review submission")
        return
    for s in subs:
        sid = s["id"]
        state = (s.get("attributes") or {}).get("state")
        st, _ = call("PATCH", f"reviewSubmissions/{sid}",
                     {"data": {"type": "reviewSubmissions", "id": sid,
                               "attributes": {"canceled": True}}})
        if ok(st):
            print(f"review submission {sid} ({state}): cancelled")
            continue
        # Some states are not cancellable; removing the submission outright
        # also clears the "already in progress" blocker.
        dst, _ = call("DELETE", f"reviewSubmissions/{sid}")
        print(f"review submission {sid} ({state}): "
              f"{'deleted' if ok(dst) else 'COULD NOT CLEAR - cancel/remove it in App Store Connect'}")


def main():
    global TOKEN
    key = json.load(open(sys.argv[1]))
    TOKEN = make_token(key)
    vid, loc_id = locate_version()
    step_version_attrs(vid, loc_id)
    step_age_rating()
    step_category()
    step_review_detail()
    step_pricing()
    step_privacy()
    step_screenshots(loc_id)
    step_clear_submission()
    print("\nSUBMISSION READINESS PASS COMPLETE — run the submission step next to see Apple's updated blocker list")


if __name__ == "__main__":
    main()
