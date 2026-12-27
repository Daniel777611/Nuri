set -euo pipefail
kit=$(cd "$(dirname "$0")" && pwd -P)
id=$3
if [[ "$4" == build ]];then
 python3 -B "$kit/viewport.py" "$1" "$2"
 cd "$2"
 xcodebuild -quiet -project src/Alpha.xcodeproj -scheme Alpha -configuration Release \
 -destination 'generic/platform=iOS Simulator' -derivedDataPath "$PWD/DD" \
 -jobs 2 -skipPackageUpdates -disableAutomaticPackageResolution ARCHS="$(uname -m)" COMPILER_INDEX_STORE_ENABLE=NO \
 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_ENTITLEMENTS= CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= \
 ONLY_ACTIVE_ARCH=YES SWIFT_COMPILATION_MODE=incremental SWIFT_OPTIMIZATION_LEVEL=-Onone DEBUG_INFORMATION_FORMAT=dwarf build >app.log 2>&1
 exit
fi
cd "$2"
bid=com.ordashtech.nuri.qa.viewport1181
app=DD/Build/Products/Release-iphonesimulator/Alpha.app
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = "$bid"
xcrun simctl install "$id" "$app"
container=$(xcrun simctl get_app_container "$id" "$bid" data)
nonce=$(uuidgen)
xcrun simctl launch --terminate-running-process "$id" "$bid" -AppleLanguages '(zh-Hans)' -AppleLocale zh_CN -Probe "$nonce"
file="$container/Documents/$nonce"
for i in {1..100};do
 if [[ -f "$file" ]] && [[ $(wc -l < "$file") -ge 6 ]];then break;fi
 sleep 1
done
cp "$file" positions.txt
xcrun simctl io "$id" screenshot probe.png
python3 -B - <<'PY'
lines=[s.split() for s in open('positions.txt')]
assert len(lines)==6
end=None
for i,(inset,multi,focus,root,top,bottom,start,stop) in enumerate(lines):
 assert float(inset)==[0,260,326][i//2] and multi==str(bool(i%2)).lower() and focus=='true'
 if end is None:end=float(bottom)
 assert abs(float(bottom)-float(root))<=1
 assert abs(end-float(inset)-float(bottom))<=1
 assert 0<=float(top)-float(stop)<=1
 assert float(bottom)-float(top)>=44 and float(stop)-float(start)>=60
 print('PASS',*lines[i])
PY
