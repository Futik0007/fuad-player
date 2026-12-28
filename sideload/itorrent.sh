#!/bin/bash
# iTorrent'i AltServer olmadan, Xcode'un kendi imzasıyla iPhone'a kurar.
#   bash <(curl -fsSL https://raw.githubusercontent.com/Futik0007/fuad-player/main/sideload/itorrent.sh)
# Ücretsiz Apple ID: 7 günde bir yeniden çalıştırılır (üstüne kurar, indirilenler silinmez).
# Hiçbir sertifikayı iptal etmez; Mac'te geçerli sertifika yoksa durur. Şifre sormaz, saklamaz.
# TEST=1: imzasız deneme (GitHub Actions) — telefon ve hesap gerekmez.
set -euo pipefail

REPO="XITRIX/iTorrent"
BUNDLE_ID="com.futik0007.itorrent"
TEAM="${TEAM:-4PY5QY799Y}"
TEST="${TEST:-}"
UDID=""

say()  { printf '\n\033[1m▸ %s\033[0m\n' "$*"; }
die()  { printf '\n\033[31m✗ %s\033[0m\n' "$1"; shift; for l in "$@"; do printf '  %s\n' "$l"; done; exit 1; }

[ "$(uname)" = Darwin ] || die "Bu dosya yalnızca Mac'te çalışır."
case "$(xcode-select -p 2>/dev/null)" in
  *Xcode*) ;;
  *) [ -d /Applications/Xcode.app ] || die "Xcode bulunamadı."; export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ;;
esac
W=$(mktemp -d "${TMPDIR:-/tmp}/itorrent.XXXXXX")
trap 'rm -rf "$W"' EXIT

if [ -z "$TEST" ]; then
  say "1/5 Sertifika kontrol ediliyor"
  FOUND=""
  while read -r sha; do
    [ -n "$sha" ] || continue
    security find-certificate -a -Z -p 2>/dev/null | awk -v s="$sha" '/^SHA-1 hash:/{on=($3==s)} on&&/BEGIN CERT/{p=1} p{print} /END CERT/{if(p)exit}' > "$W/c.pem" || true
    if openssl x509 -in "$W/c.pem" -noout -subject 2>/dev/null | grep -q "$TEAM"; then FOUND=$sha; break; fi
  done < <(security find-identity -v -p codesigning | awk '/Apple Development|iPhone Developer/{print $2}')
  [ -n "$FOUND" ] || die "Mac'te hesabına ait geçerli sertifika yok." \
    "Yeni sertifika oluşturmak AltStore'dakini bozabileceği için burada durdum." "Bu ekranın görüntüsünü Claude'a gönder."
  echo "  tamam (${FOUND:0:8}…)"

  say "2/5 iPhone aranıyor"
  xcrun devicectl list devices --json-output "$W/dev.json" >/dev/null 2>&1 || true
  DEVICE=$(/usr/bin/python3 - "$W/dev.json" <<'PY' || true
import json, sys
try: ds = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception: ds = []
ds = [d for d in ds if d.get("hardwareProperties", {}).get("deviceType") == "iPhone"]
def rank(d):
    c = d.get("connectionProperties", {})
    return (c.get("tunnelState") == "connected", c.get("transportType") == "wired", c.get("transportType") is not None)
ds.sort(key=rank, reverse=True)
if ds and rank(ds[0])[2]: print(ds[0]["identifier"], ds[0].get("hardwareProperties", {}).get("udid") or "-", ds[0].get("deviceProperties", {}).get("name", "iPhone"), sep="\t")
PY
)
  [ -n "$DEVICE" ] || die "iPhone bulunamadı." "Telefonu kabloyla bağla, kilidini aç, 'Trust / Güven' de ve yeniden çalıştır."
  IFS=$'\t' read -r DEVICE UDID NAME <<< "$DEVICE"
  echo "  $NAME"
fi

say "3/5 iTorrent'in son sürümü indiriliyor"
AUTH=(); [ -z "${GH_TOKEN:-}" ] || AUTH=(-H "Authorization: Bearer $GH_TOKEN")
curl -fsSL ${AUTH[@]+"${AUTH[@]}"} "https://api.github.com/repos/$REPO/releases/latest" -o "$W/rel.json" || die "GitHub'a ulaşılamadı. İnterneti kontrol et."
IFS=$'\t' read -r TAG URL DIGEST < <(/usr/bin/python3 - "$W/rel.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
a = [x for x in r["assets"] if x["name"].lower().endswith(".ipa")]
a.sort(key=lambda x: "tv" in x["name"].lower())
print(r["tag_name"], a[0]["browser_download_url"], a[0].get("digest") or "-", sep="\t")
PY
)
echo "  $TAG"
curl -fL# "$URL" -o "$W/app.ipa"
if [ "$DIGEST" != "-" ]; then
  [ "sha256:$(shasum -a 256 "$W/app.ipa" | cut -d' ' -f1)" = "$DIGEST" ] || die "İndirilen dosya bozuk. Yeniden dene."
fi
ditto -xk "$W/app.ipa" "$W/ipa"
APP=$(find "$W/ipa/Payload" -maxdepth 1 -name '*.app' | head -1)
[ -d "$APP" ] || die "İndirilen dosyanın içinde uygulama yok."

say "4/5 İmzalanıyor"
# Boş bir proje derleyip Xcode'a bu uygulama kimliği için izin dosyası (profil) aldırıyoruz.
mkdir -p "$W/stub/Stub.xcodeproj"
echo 'import SwiftUI
@main struct StubApp: App { var body: some Scene { WindowGroup { Text("") } } }' > "$W/stub/Stub.swift"
cat > "$W/stub/Stub.xcodeproj/project.pbxproj" <<'PBX'
// !$*UTF8*$!
{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {
A00000000000000000000001 = {isa = PBXBuildFile; fileRef = A00000000000000000000002;};
A00000000000000000000002 = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = Stub.swift; sourceTree = "<group>";};
A00000000000000000000003 = {isa = PBXFileReference; explicitFileType = wrapper.application; path = Stub.app; sourceTree = BUILT_PRODUCTS_DIR;};
A00000000000000000000004 = {isa = PBXGroup; children = (A00000000000000000000002, A00000000000000000000005); sourceTree = "<group>";};
A00000000000000000000005 = {isa = PBXGroup; children = (A00000000000000000000003); name = Products; sourceTree = "<group>";};
A00000000000000000000006 = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (A00000000000000000000001); runOnlyForDeploymentPostprocessing = 0;};
A00000000000000000000007 = {isa = PBXNativeTarget; buildConfigurationList = A00000000000000000000009; buildPhases = (A00000000000000000000006); buildRules = (); dependencies = (); name = Stub; productName = Stub; productReference = A00000000000000000000003; productType = "com.apple.product-type.application";};
A00000000000000000000008 = {isa = XCBuildConfiguration; name = Release; buildSettings = {PRODUCT_NAME = Stub; SDKROOT = iphoneos; GENERATE_INFOPLIST_FILE = YES; SWIFT_VERSION = 5.0; IPHONEOS_DEPLOYMENT_TARGET = 16.0; TARGETED_DEVICE_FAMILY = "1,2"; CODE_SIGN_STYLE = Automatic; MARKETING_VERSION = 1.0; CURRENT_PROJECT_VERSION = 1;};};
A00000000000000000000009 = {isa = XCConfigurationList; buildConfigurations = (A00000000000000000000008); defaultConfigurationName = Release;};
A0000000000000000000000A = {isa = XCBuildConfiguration; name = Release; buildSettings = {};};
A0000000000000000000000B = {isa = XCConfigurationList; buildConfigurations = (A0000000000000000000000A); defaultConfigurationName = Release;};
A0000000000000000000000C = {isa = PBXProject; attributes = {LastUpgradeCheck = 2600;}; buildConfigurationList = A0000000000000000000000B; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base); mainGroup = A00000000000000000000004; productRefGroup = A00000000000000000000005; projectDirPath = ""; projectRoot = ""; targets = (A00000000000000000000007);};
}; rootObject = A0000000000000000000000C; }
PBX
mkdir -p "$W/stub/Stub.xcodeproj/xcshareddata/xcschemes"
cat > "$W/stub/Stub.xcodeproj/xcshareddata/xcschemes/Stub.xcscheme" <<'SCH'
<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2600" version="1.7"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A00000000000000000000007" BuildableName="Stub.app" BlueprintName="Stub" ReferencedContainer="container:Stub.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction><LaunchAction buildConfiguration="Release"/></Scheme>
SCH
# Telefon hedef gösterilirse Xcode onu hesaba kendisi kaydeder (ücretsiz hesapta kayıt zamanla düşüyor).
SIGN=(-destination "id=${UDID:-}" -destination-timeout 90 -allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$TEAM")
[ -z "$TEST" ] || SIGN=(-destination generic/platform=iOS CODE_SIGNING_ALLOWED=NO)
if ! xcodebuild -project "$W/stub/Stub.xcodeproj" -scheme Stub -configuration Release -derivedDataPath "$W/stub/dd" \
     PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" "${SIGN[@]}" build > "$W/build.log" 2>&1; then
  sed "s#$W/##g" "$W/build.log" | grep -E "error:|Unable to find|platform:iOS,.*(error|$UDID)|not installed" | sort -u | head -10 || tail -15 "$W/build.log"
  xcodebuild -version | tr '\n' ' '; echo
  die "Xcode imza dosyasını alamadı." "Bu ekranın görüntüsünü Claude'a gönder."
fi
STUB="$W/stub/dd/Build/Products/Release-iphoneos/Stub.app"
[ -d "$STUB" ] || die "Xcode deneme uygulamasını üretmedi." "Bu ekranın görüntüsünü Claude'a gönder."

# Eklentiler ayrı uygulama kimliği ister; kotayı harcamamak için kilit ekranı göstergesini çıkarıyoruz.
rm -rf "$APP/PlugIns" "$APP/Extensions" "$APP/Watch" "$APP/_CodeSignature" "$APP/SC_Info" "$APP/embedded.mobileprovision"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Info.plist"
if [ -z "$TEST" ]; then
  [ -f "$STUB/embedded.mobileprovision" ] || die "Xcode izin dosyası üretmedi."
  cp "$STUB/embedded.mobileprovision" "$APP/"
  codesign -d --entitlements "$W/ent.plist" --xml "$STUB" 2>/dev/null
  (cd "$W" && codesign -d --extract-certificates=cert "$STUB" 2>/dev/null)
  ID=$(shasum -a 1 "$W/cert0" | cut -d' ' -f1 | tr 'a-f' 'A-F')
else
  printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>get-task-allow</key><true/></dict></plist>' > "$W/ent.plist"
  ID=-
fi
# İçtekiler önce, uygulama en son imzalanır.
find "$APP" -depth \( -name '*.framework' -o -name '*.dylib' -o -name '*.bundle' \) -print0 | while IFS= read -r -d '' f; do
  case "$f" in *.bundle) [ -f "$f/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$f/Info.plist" 2>/dev/null || echo .yok)" ] || continue ;; esac
  codesign -f -s "$ID" --timestamp=none "$f" 2>/dev/null
done
codesign -f -s "$ID" --timestamp=none --generate-entitlement-der --entitlements "$W/ent.plist" "$APP" 2>/dev/null
codesign --verify --deep --strict "$APP" || die "İmza doğrulanamadı."
echo "  tamam"

if [ -n "$TEST" ]; then
  /usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" -c "Print :CFBundleShortVersionString" -c "Print :MinimumOSVersion" "$APP/Info.plist"
  codesign -d --entitlements - "$APP"; ls "$APP" | head -40; ls "$APP/Frameworks" 2>/dev/null || true
  echo "TEST tamam"; exit 0
fi

say "5/5 Telefona kuruluyor"
if ! xcrun devicectl device install app --device "$DEVICE" "$APP" > "$W/inst.log" 2>&1; then
  grep -iE "error|reason|maximum|unable" "$W/inst.log" | head -8 || tail -12 "$W/inst.log"
  if grep -qi "maximum number" "$W/inst.log"; then
    die "Telefonda 3 uygulama sınırı dolu." "Xcode'dan kalmış eski Slovo duruyorsa onu sil. Fuad Player'ı ve AltStore'u silme."
  fi
  die "Telefona kurulamadı." "Telefonun kilidi açık mı, Developer Mode açık mı bak. Olmazsa bu ekranın görüntüsünü Claude'a gönder."
fi
printf '\n\033[32m✓ iTorrent kuruldu.\033[0m\n'
echo "  İlk açılışta 'Untrusted Developer' derse: Settings → General → VPN & Device Management → hesabın → Trust."
echo "  $(date -v+7d '+%d.%m.%Y') tarihinden önce aynı komutu yeniden çalıştır (indirdiklerin kalır)."
