#!/bin/bash
#
# Usage: ./repack.sh /path/to/target.apk
#
# Extracts manifest info from the target APK, regenerates the shell project
# configuration, builds, zipaligns, and signs the output APK.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -z "${ANDROID_HOME:-}" ]; then
    echo "Error: ANDROID_HOME is not set."
    exit 1
fi

BUILD_TOOLS_DIR="${ANDROID_BUILD_TOOLS:-}"
if [ -z "$BUILD_TOOLS_DIR" ]; then
    BUILD_TOOLS_DIR="$(find "$ANDROID_HOME/build-tools" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V | tail -1)"
fi
if [ -z "$BUILD_TOOLS_DIR" ] || [ ! -x "$BUILD_TOOLS_DIR/aapt2" ]; then
    echo "Error: Android build tools not found under $ANDROID_HOME/build-tools"
    exit 1
fi

AAPT2="${AAPT2:-$BUILD_TOOLS_DIR/aapt2}"
ZIPALIGN="${ZIPALIGN:-$BUILD_TOOLS_DIR/zipalign}"
APKSIGNER="${APKSIGNER:-$BUILD_TOOLS_DIR/apksigner}"
DEFAULT_JAVA_HOME="/home/ai/.jdks/ms-21.0.10"
if [ -z "${JAVA_HOME:-}" ] && [ -d "$DEFAULT_JAVA_HOME" ]; then
    export JAVA_HOME="$DEFAULT_JAVA_HOME"
fi
KEYSTORE="${SCRIPT_DIR}/shell.keystore"
KS_PASS="android"
KS_ALIAS="shell"

if [ -z "$1" ]; then
    echo "Usage: $0 <path-to-target.apk>"
    exit 1
fi

TARGET_APK="$(realpath "$1")"
if [ ! -f "$TARGET_APK" ]; then
    echo "Error: File not found: $TARGET_APK"
    exit 1
fi

echo "[1/6] Analyzing target APK..."

BADGING=$($AAPT2 dump badging "$TARGET_APK" 2>/dev/null)
PACKAGE=$(echo "$BADGING" | grep "^package:" | sed "s/^package: name='\([^']*\)'.*/\1/")
VERSION_CODE=$(echo "$BADGING" | grep "^package:" | sed "s/.*versionCode='\([^']*\)'.*/\1/")
VERSION_NAME=$(echo "$BADGING" | grep "^package:" | sed "s/.*versionName='\([^']*\)'.*/\1/")
APP_LABEL=$(echo "$BADGING" | grep "^application-label:" | head -1 | sed "s/^application-label:'//" | sed "s/'$//")
LAUNCHER_ACTIVITY=$(echo "$BADGING" | grep "launchable-activity" | head -1 | sed "s/.*name='\([^']*\)'.*/\1/")

XMLTREE=$($AAPT2 dump xmltree "$TARGET_APK" --file AndroidManifest.xml 2>/dev/null)
APP_CLASS=$(echo "$XMLTREE" | grep -A10 "E: application" | grep "android:name" | head -1 | grep -oP 'Raw: "\K[^"]+')

if [ -z "$APP_CLASS" ]; then
    APP_CLASS="android.app.Application"
fi
if [ -z "$APP_LABEL" ]; then
    APP_LABEL="App"
fi

echo "  Package:     $PACKAGE"
echo "  Version:     $VERSION_NAME ($VERSION_CODE)"
echo "  Application: $APP_CLASS"
echo "  Launcher:    $LAUNCHER_ACTIVITY"
echo "  Label:       $APP_LABEL"

echo "[2/6] Encrypting and copying APK to assets..."
mkdir -p "${SCRIPT_DIR}/app/src/main/assets"
python3 -c "
import sys
key = bytes([0x4A, 0x6F, 0xB3, 0x17, 0xE2, 0x5C, 0x9A, 0x38, 0xD1, 0x7E, 0x24, 0xF6, 0x0B, 0xC5, 0x63, 0xA8])
with open(sys.argv[1], 'rb') as f_in, open(sys.argv[2], 'wb') as f_out:
    idx = 0
    while True:
        chunk = f_in.read(8192)
        if not chunk:
            break
        out = bytearray(chunk)
        for i in range(len(out)):
            out[i] ^= key[idx % len(key)]
            idx += 1
        f_out.write(out)
" "$TARGET_APK" "${SCRIPT_DIR}/app/src/main/assets/libcore_jni.so"

echo "[3/6] Updating ShellApp.java..."
SHELL_APP="${SCRIPT_DIR}/app/src/main/java/com/shell/loader/ShellApp.java"
sed -i "s|private static final String TARGET_APP_CLASS = \"[^\"]*\"|private static final String TARGET_APP_CLASS = \"${APP_CLASS}\"|" "$SHELL_APP"

echo "[4/6] Updating build.gradle..."
BUILD_GRADLE="${SCRIPT_DIR}/app/build.gradle"
sed -i "s|applicationId \"[^\"]*\"|applicationId \"${PACKAGE}\"|" "$BUILD_GRADLE"
sed -i "s|versionCode [0-9]*|versionCode ${VERSION_CODE}|" "$BUILD_GRADLE"
sed -i "s|versionName \"[^\"]*\"|versionName \"${VERSION_NAME}\"|" "$BUILD_GRADLE"

echo "[5/6] Generating AndroidManifest.xml..."
MANIFEST="${SCRIPT_DIR}/app/src/main/AndroidManifest.xml"

python3 - "$TARGET_APK" "$PACKAGE" "$APP_LABEL" "$MANIFEST" "$AAPT2" << 'PYEOF'
import sys
import subprocess
import re
import os
from xml.sax.saxutils import escape as xml_escape

target_apk = sys.argv[1]
package = sys.argv[2]
app_label = sys.argv[3]
manifest_path = sys.argv[4]
aapt2 = sys.argv[5]

manifest_warnings = []

result = subprocess.run(
    [aapt2, "dump", "xmltree", target_apk, "--file", "AndroidManifest.xml"],
    capture_output=True, text=True
)
lines = result.stdout.splitlines()

badging = subprocess.run(
    [aapt2, "dump", "badging", target_apk],
    capture_output=True, text=True
).stdout

resources = subprocess.run(
    [aapt2, "dump", "resources", target_apk],
    capture_output=True, text=True
).stdout

resource_names = {}
for line in resources.splitlines():
    m = re.match(r"\s*resource (0x[0-9a-fA-F]+) ([^/]+)/(.+)$", line)
    if m:
        resource_names[int(m.group(1), 16)] = (m.group(2), m.group(3).strip())

framework_resource_names = {}
platforms_dir = os.path.join(os.environ.get("ANDROID_HOME", ""), "platforms")
if os.path.isdir(platforms_dir):
    platforms = []
    for entry in os.listdir(platforms_dir):
        m = re.match(r"android-(\d+)$", entry)
        jar = os.path.join(platforms_dir, entry, "android.jar")
        if m and os.path.exists(jar):
            platforms.append((int(m.group(1)), jar))
    if platforms:
        android_jar = sorted(platforms)[-1][1]
        framework_resources = subprocess.run(
            [aapt2, "dump", "resources", android_jar],
            capture_output=True, text=True
        ).stdout
        for line in framework_resources.splitlines():
            m = re.match(r"\s*resource (0x[0-9a-fA-F]+) ([^/]+)/(.+?)(?:\s+PUBLIC)?$", line)
            if m:
                framework_resource_names[int(m.group(1), 16)] = (m.group(2), m.group(3).strip())

referenced_resources = {}
referenced_styles = {}

# Extract permissions
permissions = set()
for line in badging.splitlines():
    m = re.match(r"uses-permission.*?name='([^']+)'", line)
    if m:
        permissions.add(m.group(1))

# Extract features
features = {}
for line in badging.splitlines():
    m = re.search(r"uses-feature.*?name='([^']+)'", line)
    if m:
        features[m.group(1)] = {"name": m.group(1), "required": "false", "glEsVersion": None}

# Extract custom permission declarations
perm_decls = []
for i, line in enumerate(lines):
    if "E: permission " in line and "uses-permission" not in line:
        for j in range(i+1, min(i+5, len(lines))):
            m = re.search(r'Raw: "([^"]+)"', lines[j])
            if m and "android:name" in lines[j]:
                perm_decls.append(m.group(1))
                break

# Helper functions
def get_raw(line):
    m = re.search(r'Raw: "([^"]*)"', line)
    return m.group(1) if m else None

def get_hex(line):
    m = re.search(r'=0x([0-9a-fA-F]+)', line)
    return int(m.group(1), 16) if m else None

def xml_attr(value):
    return xml_escape(str(value), {'"': '&quot;'})

def get_attr_name(line):
    m = re.search(r'http://schemas.android.com/apk/res/android:([A-Za-z0-9_]+)\(', line)
    return m.group(1) if m else None

def get_resource_ref(line, expected_type=None):
    raw = get_raw(line)
    if raw:
        return raw

    m = re.search(r'=@0x([0-9a-fA-F]+)', line)
    if not m:
        return None

    res_id = int(m.group(1), 16)
    if (res_id >> 24) == 0x01:
        res = framework_resource_names.get(res_id)
        if not res:
            return None
        res_type, res_name = res
        if expected_type and res_type != expected_type:
            return None
        return f"@android:{res_type}/{res_name}"

    res = resource_names.get(res_id)
    if not res:
        return None

    res_type, res_name = res
    if expected_type and res_type != expected_type:
        return None

    referenced_resources[f"{res_type}/{res_name}"] = res_id
    if res_type == "style":
        referenced_styles[res_name] = res_id

    return f"@{res_type}/{res_name}"

def get_bool(line):
    m = re.search(r'=(true|false)', line)
    if m:
        return m.group(1)
    v = get_hex(line)
    if v is not None:
        return "true" if v != 0 else "false"
    return None

def get_decimal_or_hex(line):
    raw = get_raw(line)
    if raw and re.fullmatch(r"-?\d+", raw):
        return raw
    v = get_hex(line)
    if v is not None:
        return str(v)
    m = re.search(r'=(-?\d+)(?:\s|$)', line)
    return m.group(1) if m else None

def get_int_value(line):
    v = get_hex(line)
    if v is not None:
        return v
    raw = get_raw(line)
    if raw and re.fullmatch(r"-?\d+", raw):
        return int(raw)
    m = re.search(r'\)=(-?\d+)(?:\s|$)', line)
    return int(m.group(1)) if m else None

def indent_level(line):
    return len(line) - len(line.lstrip())

def get_enum(line, mapping):
    v = get_int_value(line)
    return mapping.get(v) if v is not None else None

def get_flags(line, mapping):
    v = get_hex(line)
    if v is None:
        return None
    parts = [name for bit, name in mapping if v & bit]
    return "|".join(parts) if parts else None

BOOL_ATTRS = {
    "allowBackup", "supportsRtl", "extractNativeLibs",
    "usesCleartextTraffic", "requestLegacyExternalStorage", "largeHeap",
    "vmSafeMode", "restoreAnyVersion", "testOnly", "allowClearUserData",
    "killAfterRestore", "hasCode", "enableOnBackInvokedCallback",
    "allowNativeHeapPointerTagging", "forceDarkAllowed", "persistent",
    "requiredForAllUsers",
    "exported", "enabled", "grantUriPermissions", "directBootAware",
    "supportsPictureInPicture", "alwaysRetainTaskState",
    "excludeFromRecents", "clearTaskOnLaunch", "stateNotNeeded",
    "resizeableActivity", "noHistory", "finishOnTaskLaunch",
    "autoRemoveFromRecents", "hardwareAccelerated", "multiprocess",
    "singleUser", "stopWithTask", "isolatedProcess", "externalService",
    "visibleToInstantApps", "turnScreenOn", "showWhenLocked",
    "allowEmbedded", "canDisplayOnRemoteDevices", "inheritShowWhenLocked",
    "immersive", "relinquishTaskIdentity", "allowTaskReparenting",
}

STRING_ATTRS = {
    "permission", "readPermission", "writePermission", "process",
    "authorities", "taskAffinity", "targetActivity", "parentActivityName",
    "backupAgent", "manageSpaceActivity", "zygotePreloadName",
    "splitName", "requiredAccountType", "restrictedAccountType",
    "appCategory",
}

INT_ATTRS = {"maxRecents", "initOrder", "priority", "order"}

RESOURCE_ATTRS = {
    "theme": "style",
    "label": None,
    "description": None,
    "icon": None,
    "roundIcon": None,
    "logo": None,
    "banner": None,
}

LAUNCH_MODE = {0: "standard", 1: "singleTop", 2: "singleTask", 3: "singleInstance", 4: "singleInstancePerTask"}
DOCUMENT_LAUNCH_MODE = {0: "none", 1: "intoExisting", 2: "always", 3: "never"}
PERSISTABLE_MODE = {0: "persistRootOnly", 1: "persistNever", 2: "persistAcrossReboots"}
LOCK_TASK_MODE = {0: "normal", 1: "never", 2: "if_whitelisted", 3: "always"}
SCREEN_ORIENTATION = {
    0: "landscape",
    1: "portrait",
    2: "user",
    3: "behind",
    4: "sensor",
    5: "nosensor",
    6: "sensorLandscape",
    7: "sensorPortrait",
    8: "reverseLandscape",
    9: "reversePortrait",
    10: "fullSensor",
    11: "userLandscape",
    12: "userPortrait",
    13: "fullUser",
    14: "locked",
    15: "unspecified",
    16: "fullUser",
}
FOREGROUND_SERVICE_TYPE = [
    (0x00000001, "dataSync"),
    (0x00000002, "mediaPlayback"),
    (0x00000004, "phoneCall"),
    (0x00000008, "location"),
    (0x00000010, "connectedDevice"),
    (0x00000020, "mediaProjection"),
    (0x00000040, "camera"),
    (0x00000080, "microphone"),
    (0x00000100, "health"),
    (0x00000200, "remoteMessaging"),
    (0x00000400, "systemExempted"),
    (0x00000800, "shortService"),
    (0x00001000, "fileManagement"),
    (0x00002000, "mediaProcessing"),
    (0x40000000, "specialUse"),
]
CONFIG_CHANGES = [
    (0x0001, "mcc"),
    (0x0002, "mnc"),
    (0x0004, "locale"),
    (0x0008, "touchscreen"),
    (0x0010, "keyboard"),
    (0x0020, "keyboardHidden"),
    (0x0040, "navigation"),
    (0x0080, "orientation"),
    (0x0100, "screenLayout"),
    (0x0200, "uiMode"),
    (0x0400, "screenSize"),
    (0x0800, "smallestScreenSize"),
    (0x1000, "density"),
    (0x2000, "layoutDirection"),
    (0x40000000, "fontScale"),
]
WINDOW_SOFT_INPUT_STATE = {
    0: "stateUnspecified",
    1: "stateUnchanged",
    2: "stateHidden",
    3: "stateAlwaysHidden",
    4: "stateVisible",
    5: "stateAlwaysVisible",
}
WINDOW_SOFT_INPUT_ADJUST = {
    0x00: "adjustUnspecified",
    0x10: "adjustResize",
    0x20: "adjustPan",
    0x30: "adjustNothing",
}

def decode_window_soft_input(line):
    v = get_hex(line)
    if v is None:
        return None
    parts = []
    state = v & 0x0F
    adjust = v & 0xF0
    if state in WINDOW_SOFT_INPUT_STATE and state != 0:
        parts.append(WINDOW_SOFT_INPUT_STATE[state])
    if adjust in WINDOW_SOFT_INPUT_ADJUST and adjust != 0:
        parts.append(WINDOW_SOFT_INPUT_ADJUST[adjust])
    return "|".join(parts) if parts else None

def decode_attr(attr_name, line):
    if attr_name in BOOL_ATTRS:
        value = get_bool(line)
        if value is not None:
            return value
        return get_resource_ref(line, "bool")
    if attr_name in STRING_ATTRS:
        return get_raw(line)
    if attr_name in INT_ATTRS:
        return get_decimal_or_hex(line)
    if attr_name in RESOURCE_ATTRS:
        raw = get_raw(line)
        if raw and not raw.startswith("@"):
            return raw
        return get_resource_ref(line, RESOURCE_ATTRS[attr_name])
    if attr_name == "foregroundServiceType":
        return get_flags(line, FOREGROUND_SERVICE_TYPE)
    if attr_name == "configChanges":
        return get_flags(line, CONFIG_CHANGES)
    if attr_name == "windowSoftInputMode":
        return decode_window_soft_input(line)
    if attr_name == "launchMode":
        return get_enum(line, LAUNCH_MODE)
    if attr_name == "screenOrientation":
        return get_enum(line, SCREEN_ORIENTATION)
    if attr_name == "persistableMode":
        return get_enum(line, PERSISTABLE_MODE)
    if attr_name == "documentLaunchMode":
        return get_enum(line, DOCUMENT_LAUNCH_MODE)
    if attr_name == "lockTaskMode":
        return get_enum(line, LOCK_TASK_MODE)
    return None

APPLICATION_PASSTHROUGH_ATTRS = {
    "theme", "allowBackup", "hardwareAccelerated", "supportsRtl",
    "extractNativeLibs", "usesCleartextTraffic", "resizeableActivity",
    "requestLegacyExternalStorage", "largeHeap", "vmSafeMode",
    "restoreAnyVersion", "testOnly", "allowClearUserData",
    "killAfterRestore", "hasCode", "enableOnBackInvokedCallback",
    "allowNativeHeapPointerTagging", "forceDarkAllowed", "persistent",
    "requiredForAllUsers", "appCategory",
}

for i, line in enumerate(lines):
    if "E: uses-feature" not in line:
        continue
    feature_indent = indent_level(line)
    name = None
    required = None
    gl_es_version = None
    j = i + 1
    while j < len(lines):
        fl = lines[j]
        fs = fl.strip()
        if fs.startswith("E: ") and indent_level(fl) <= feature_indent:
            break
        if "android:name" in fs:
            name = get_raw(fl)
        elif "android:required" in fs:
            required = get_bool(fl)
        elif "android:glEsVersion" in fs:
            v = get_hex(fl)
            if v is not None:
                gl_es_version = f"0x{v:08x}"
        j += 1
    key = name or f"glEsVersion:{gl_es_version}"
    if key:
        features[key] = {"name": name, "required": required, "glEsVersion": gl_es_version}

# Parse application-level attributes that affect every activity.
application_attrs = {}
for i, line in enumerate(lines):
    if "E: application " not in line:
        continue

    app_indent = indent_level(line)
    j = i + 1
    while j < len(lines):
        l = lines[j]
        ls = l.strip()
        l_indent = indent_level(l)

        if ls.startswith("E: ") and l_indent <= app_indent:
            break
        if ls.startswith("E: "):
            break

        attr_name = get_attr_name(ls)
        if attr_name in APPLICATION_PASSTHROUGH_ATTRS:
            value = decode_attr(attr_name, l)
            if value is not None:
                application_attrs[attr_name] = value
        j += 1
    break

# Parse components
in_application = False
components = []
current = None
current_intents = []
current_meta = []
current_props = []

i = 0
while i < len(lines):
    line = lines[i]
    stripped = line.strip()

    if "E: application " in stripped:
        in_application = True
        i += 1
        continue

    if not in_application:
        i += 1
        continue

    comp_match = re.match(r'\s*E: (activity|activity-alias|service|receiver|provider) ', line)
    if comp_match:
        if current:
            components.append((current, current_intents, current_meta, current_props))
        current = {"type": comp_match.group(1), "name": "", "exported": None, "attrs": {}}
        current_intents = []
        current_meta = []
        current_props = []
        comp_indent = indent_level(line)
        i += 1

        while i < len(lines):
            l = lines[i]
            l_indent = indent_level(l)
            ls = l.strip()

            if ls.startswith("E: ") and l_indent <= comp_indent:
                break

            if ls.startswith("E: intent-filter"):
                intent = {"actions": [], "categories": [], "data": []}
                if_indent = l_indent
                i += 1
                while i < len(lines):
                    il = lines[i]
                    il_indent = indent_level(il)
                    ils = il.strip()
                    if ils.startswith("E: ") and il_indent <= if_indent:
                        break
                    if "E: action" in ils:
                        i += 1
                        while i < len(lines) and not lines[i].strip().startswith("E: "):
                            if "android:name" in lines[i]:
                                v = get_raw(lines[i])
                                if v:
                                    intent["actions"].append(v)
                                break
                            i += 1
                    elif "E: category" in ils:
                        i += 1
                        while i < len(lines) and not lines[i].strip().startswith("E: "):
                            if "android:name" in lines[i]:
                                v = get_raw(lines[i])
                                if v:
                                    intent["categories"].append(v)
                                break
                            i += 1
                    elif "E: data" in ils:
                        data_attrs = {}
                        i += 1
                        while i < len(lines):
                            dl = lines[i].strip()
                            if dl.startswith("E: ") or (dl.startswith("A: ") == False and dl != ""):
                                break
                            if not dl.startswith("A: "):
                                break
                            if "android:scheme" in dl:
                                data_attrs["scheme"] = get_raw(lines[i])
                            elif "android:mimeType" in dl:
                                data_attrs["mimeType"] = get_raw(lines[i])
                            elif "android:host" in dl:
                                data_attrs["host"] = get_raw(lines[i])
                            elif "android:path" in dl:
                                data_attrs["path"] = get_raw(lines[i])
                            elif "android:pathPrefix" in dl:
                                data_attrs["pathPrefix"] = get_raw(lines[i])
                            elif "android:pathPattern" in dl:
                                data_attrs["pathPattern"] = get_raw(lines[i])
                            elif "android:pathSuffix" in dl:
                                data_attrs["pathSuffix"] = get_raw(lines[i])
                            elif "android:pathAdvancedPattern" in dl:
                                data_attrs["pathAdvancedPattern"] = get_raw(lines[i])
                            elif "android:port" in dl:
                                data_attrs["port"] = get_raw(lines[i]) or get_decimal_or_hex(lines[i])
                            elif "android:ssp" in dl:
                                data_attrs["ssp"] = get_raw(lines[i])
                            elif "android:sspPrefix" in dl:
                                data_attrs["sspPrefix"] = get_raw(lines[i])
                            elif "android:sspPattern" in dl:
                                data_attrs["sspPattern"] = get_raw(lines[i])
                            elif "android:sspAdvancedPattern" in dl:
                                data_attrs["sspAdvancedPattern"] = get_raw(lines[i])
                            elif "android:mimeGroup" in dl:
                                data_attrs["mimeGroup"] = get_raw(lines[i])
                            i += 1
                        if data_attrs:
                            intent["data"].append(data_attrs)
                        continue
                    i += 1
                current_intents.append(intent)
                continue

            elif ls.startswith("E: meta-data"):
                meta_name = ""
                meta_value = ""
                meta_resource = ""
                md_indent = l_indent
                i += 1
                while i < len(lines):
                    ml = lines[i]
                    ml_indent = indent_level(ml)
                    if ml.strip().startswith("E: ") and ml_indent <= md_indent:
                        break
                    if "android:name" in ml:
                        meta_name = get_raw(ml) or ""
                    elif "android:resource" in ml:
                        meta_resource = get_resource_ref(ml) or ""
                    elif "android:value" in ml:
                        r = get_raw(ml)
                        if r is not None:
                            meta_value = r
                        else:
                            b = get_bool(ml)
                            if b:
                                meta_value = b
                    i += 1
                if meta_name:
                    current_meta.append({"name": meta_name, "value": meta_value, "resource": meta_resource})
                continue

            elif ls.startswith("E: property"):
                prop_name = ""
                prop_value = ""
                prop_resource = ""
                prop_indent = l_indent
                i += 1
                while i < len(lines):
                    pl = lines[i]
                    pl_indent = indent_level(pl)
                    if pl.strip().startswith("E: ") and pl_indent <= prop_indent:
                        break
                    if "android:name" in pl:
                        prop_name = get_raw(pl) or ""
                    elif "android:resource" in pl:
                        prop_resource = get_resource_ref(pl) or ""
                    elif "android:value" in pl:
                        r = get_raw(pl)
                        if r is not None:
                            prop_value = r
                        else:
                            b = get_bool(pl)
                            if b:
                                prop_value = b
                    i += 1
                if prop_name:
                    current_props.append({"name": prop_name, "value": prop_value, "resource": prop_resource})
                continue

            # Parse component attributes
            if "android:name" in ls and not current["name"]:
                current["name"] = get_raw(l) or ""
            elif "android:exported" in ls:
                current["exported"] = decode_attr("exported", l)
            elif "android:permission" in ls:
                current["attrs"]["permission"] = get_raw(l)
            elif "android:process" in ls:
                current["attrs"]["process"] = get_raw(l)
            elif "android:authorities" in ls:
                current["attrs"]["authorities"] = get_raw(l)
            elif "android:grantUriPermissions" in ls:
                current["attrs"]["grantUriPermissions"] = decode_attr("grantUriPermissions", l)
            elif "android:foregroundServiceType" in ls:
                value = decode_attr("foregroundServiceType", l)
                if value:
                    current["attrs"]["foregroundServiceType"] = value
            elif "android:launchMode" in ls:
                value = decode_attr("launchMode", l)
                if value:
                    current["attrs"]["launchMode"] = value
            elif "android:taskAffinity" in ls:
                current["attrs"]["taskAffinity"] = get_raw(l)
            elif "android:configChanges" in ls:
                value = decode_attr("configChanges", l)
                if value:
                    current["attrs"]["configChanges"] = value
            elif "android:windowSoftInputMode" in ls:
                value = decode_attr("windowSoftInputMode", l)
                if value:
                    current["attrs"]["windowSoftInputMode"] = value
            elif "android:screenOrientation" in ls:
                value = decode_attr("screenOrientation", l)
                if value:
                    current["attrs"]["screenOrientation"] = value
            elif "android:theme" in ls:
                r = get_resource_ref(l, "style")
                if r:
                    current["attrs"]["theme"] = r
            elif "android:enabled" in ls:
                current["attrs"]["enabled"] = decode_attr("enabled", l)
            elif "android:directBootAware" in ls:
                current["attrs"]["directBootAware"] = decode_attr("directBootAware", l)
            elif "android:supportsPictureInPicture" in ls:
                current["attrs"]["supportsPictureInPicture"] = decode_attr("supportsPictureInPicture", l)
            elif "android:alwaysRetainTaskState" in ls:
                current["attrs"]["alwaysRetainTaskState"] = decode_attr("alwaysRetainTaskState", l)
            elif "android:excludeFromRecents" in ls:
                current["attrs"]["excludeFromRecents"] = decode_attr("excludeFromRecents", l)
            elif "android:clearTaskOnLaunch" in ls:
                current["attrs"]["clearTaskOnLaunch"] = decode_attr("clearTaskOnLaunch", l)
            elif "android:stateNotNeeded" in ls:
                current["attrs"]["stateNotNeeded"] = decode_attr("stateNotNeeded", l)
            elif "android:resizeableActivity" in ls:
                current["attrs"]["resizeableActivity"] = decode_attr("resizeableActivity", l)
            elif "android:persistableMode" in ls:
                value = decode_attr("persistableMode", l)
                if value:
                    current["attrs"]["persistableMode"] = value
            else:
                attr_name = get_attr_name(ls)
                if attr_name and attr_name not in ("name", "exported") and attr_name not in current["attrs"]:
                    value = decode_attr(attr_name, l)
                    if value is not None:
                        current["attrs"][attr_name] = value

            i += 1
        continue

    i += 1

if current:
    components.append((current, current_intents, current_meta, current_props))

app_dir = os.path.abspath(os.path.join(os.path.dirname(manifest_path), "../.."))
build_dir = os.path.join(app_dir, "build")
os.makedirs(build_dir, exist_ok=True)

# Generate stub manifest resources so the source manifest can compile. AAPT
# assigns shell-local IDs; after the build, the binary manifest is patched back
# to payload IDs so PackageManager/ActivityInfo resolve through the injected APK.
source_res_dir = os.path.join(os.path.dirname(manifest_path), "res")
res_dir = os.path.join(build_dir, "generated", "manifest-res", "res")
values_dir = os.path.join(res_dir, "values")
os.makedirs(values_dir, exist_ok=True)
generated_stubs_list = os.path.join(build_dir, "generated-manifest-stubs.txt")
generated_stubs = []

def is_safe_generated_path(path):
    abs_path = os.path.abspath(path)
    abs_res_dir = os.path.abspath(res_dir)
    abs_source_res_dir = os.path.abspath(source_res_dir)
    return abs_path.startswith(abs_res_dir + os.sep) or abs_path.startswith(abs_source_res_dir + os.sep)

if os.path.exists(generated_stubs_list):
    with open(generated_stubs_list) as old_stubs:
        for old_path in old_stubs:
            old_path = old_path.strip()
            if not old_path or not is_safe_generated_path(old_path) or not os.path.exists(old_path):
                continue
            try:
                with open(old_path) as old_file:
                    old_content = old_file.read(256)
                if "__shell_manifest_stub__" in old_content:
                    os.remove(old_path)
            except OSError:
                pass

generated_styles_path = os.path.join(values_dir, "generated_styles.xml")
generated_refs_path = os.path.join(values_dir, "generated_manifest_refs.xml")
for source_stale_path in (
    os.path.join(source_res_dir, "values", "generated_styles.xml"),
    os.path.join(source_res_dir, "values", "generated_manifest_refs.xml"),
):
    if os.path.exists(source_stale_path):
        os.remove(source_stale_path)
for stale_path in (
    os.path.join(values_dir, "public.xml"),
    os.path.join(values_dir, "generated_public.xml"),
    generated_refs_path,
):
    if os.path.exists(stale_path):
        os.remove(stale_path)

if referenced_styles:
    with open(generated_styles_path, "w") as sf:
        sf.write('<?xml version="1.0" encoding="utf-8"?>\n')
        sf.write('<resources>\n')
        for name in sorted(referenced_styles):
            sf.write(f'    <style name="{xml_attr(name)}" parent="@android:style/Theme.Material" />\n')
        sf.write('</resources>\n')

else:
    if os.path.exists(generated_styles_path):
        os.remove(generated_styles_path)

value_ref_writers = {
    "string": lambda name: f'    <string name="{xml_attr(name)}"></string>\n',
    "bool": lambda name: f'    <bool name="{xml_attr(name)}">false</bool>\n',
    "integer": lambda name: f'    <integer name="{xml_attr(name)}">0</integer>\n',
    "color": lambda name: f'    <color name="{xml_attr(name)}">#000000</color>\n',
    "dimen": lambda name: f'    <dimen name="{xml_attr(name)}">0dp</dimen>\n',
}
value_refs = []
for key in sorted(referenced_resources):
    res_type, res_name = key.split("/", 1)
    writer = value_ref_writers.get(res_type)
    if writer:
        value_refs.append(writer(res_name))

if value_refs:
    with open(generated_refs_path, "w") as vf:
        vf.write('<?xml version="1.0" encoding="utf-8"?>\n')
        vf.write('<resources>\n')
        for item in value_refs:
            vf.write(item)
        vf.write('</resources>\n')

def write_stub_if_missing(res_type, res_name, content):
    base = os.path.join(res_dir, res_type)
    os.makedirs(base, exist_ok=True)
    path = os.path.join(base, f"{res_name}.xml")
    if not os.path.exists(path):
        with open(path, "w") as stub:
            stub.write(content)
        generated_stubs.append(path)

vector_stub = '''<?xml version="1.0" encoding="utf-8"?>
<!-- __shell_manifest_stub__ -->
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="1dp"
    android:height="1dp"
    android:viewportWidth="1"
    android:viewportHeight="1">
    <path android:fillColor="#00000000" android:pathData="M0,0h1v1h-1z" />
</vector>
'''
xml_stub = '''<?xml version="1.0" encoding="utf-8"?>
<!-- __shell_manifest_stub__ -->
<stub xmlns:android="http://schemas.android.com/apk/res/android" />
'''
layout_stub = '''<?xml version="1.0" encoding="utf-8"?>
<!-- __shell_manifest_stub__ -->
<FrameLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:layout_width="0dp"
    android:layout_height="0dp" />
'''
menu_stub = '''<?xml version="1.0" encoding="utf-8"?>
<!-- __shell_manifest_stub__ -->
<menu xmlns:android="http://schemas.android.com/apk/res/android" />
'''
for key in sorted(referenced_resources):
    res_type, res_name = key.split("/", 1)
    if res_type in ("drawable", "mipmap"):
        write_stub_if_missing(res_type, res_name, vector_stub)
    elif res_type == "xml":
        write_stub_if_missing("xml", res_name, xml_stub)
    elif res_type == "layout":
        write_stub_if_missing("layout", res_name, layout_stub)
    elif res_type == "menu":
        write_stub_if_missing("menu", res_name, menu_stub)

manifest_id_map = os.path.join(build_dir, "manifest-resource-id-map.txt")
theme_id_map = os.path.join(build_dir, "theme-id-map.txt")
with open(generated_stubs_list, "w") as stubs_file:
    for path in generated_stubs:
        stubs_file.write(f"{path}\n")
if referenced_resources:
    with open(manifest_id_map, "w") as mf:
        for key, res_id in sorted(referenced_resources.items(), key=lambda item: item[1]):
            mf.write(f"{key} 0x{res_id:08x}\n")
    with open(theme_id_map, "w") as mf:
        for name, res_id in sorted(referenced_styles.items(), key=lambda item: item[1]):
            mf.write(f"style/{name} 0x{res_id:08x}\n")
else:
    for stale_path in (manifest_id_map, theme_id_map):
        if os.path.exists(stale_path):
            os.remove(stale_path)

# Extract queries packages
query_packages = []
in_queries = False
for i, line in enumerate(lines):
    if "E: queries" in line:
        in_queries = True
        continue
    if in_queries:
        if "E: application" in line:
            break
        if "E: package" in line:
            for j in range(i+1, min(i+3, len(lines))):
                if "android:name" in lines[j]:
                    v = get_raw(lines[j])
                    if v:
                        query_packages.append(v)
                    break

# Write manifest
with open(manifest_path, 'w') as f:
    f.write('<?xml version="1.0" encoding="utf-8"?>\n')
    f.write('<manifest xmlns:android="http://schemas.android.com/apk/res/android"\n')
    f.write('    xmlns:tools="http://schemas.android.com/tools">\n\n')

    for p in sorted(perm_decls):
        f.write(f'    <permission android:name="{xml_attr(p)}" android:protectionLevel="signature" />\n')
    if perm_decls:
        f.write('\n')

    for p in sorted(permissions):
        f.write(f'    <uses-permission android:name="{xml_attr(p)}" />\n')
    f.write('\n')

    for feat in sorted(features.values(), key=lambda item: item.get("name") or item.get("glEsVersion") or ""):
        attrs = []
        if feat.get("name"):
            attrs.append(f'android:name="{xml_attr(feat["name"])}"')
        if feat.get("glEsVersion"):
            attrs.append(f'android:glEsVersion="{xml_attr(feat["glEsVersion"])}"')
        if feat.get("required") is not None:
            attrs.append(f'android:required="{xml_attr(feat["required"])}"')
        if attrs:
            f.write(f'    <uses-feature {" ".join(attrs)} />\n')
    f.write('\n')

    if query_packages:
        f.write('    <queries>\n')
        for qp in query_packages:
            f.write(f'        <package android:name="{xml_attr(qp)}" />\n')
        f.write('        <intent>\n')
        f.write('            <action android:name="android.intent.action.VIEW" />\n')
        f.write('            <category android:name="android.intent.category.BROWSABLE" />\n')
        f.write('            <data android:scheme="https" />\n')
        f.write('        </intent>\n')
        f.write('        <intent>\n')
        f.write('            <action android:name="android.intent.action.VIEW" />\n')
        f.write('            <data android:mimeType="*/*" />\n')
        f.write('        </intent>\n')
        f.write('    </queries>\n\n')

    f.write('    <application\n')
    f.write('        android:name="com.shell.loader.ShellApp"\n')
    application_defaults = {
        "allowBackup": "true",
        "hardwareAccelerated": "true",
        "supportsRtl": "true",
        "extractNativeLibs": "true",
        "usesCleartextTraffic": "true",
        "resizeableActivity": "true",
    }
    application_order = [
        "theme", "allowBackup", "hardwareAccelerated", "supportsRtl",
        "extractNativeLibs", "usesCleartextTraffic", "resizeableActivity",
        "requestLegacyExternalStorage", "largeHeap", "vmSafeMode",
        "restoreAnyVersion", "testOnly", "allowClearUserData",
        "killAfterRestore", "hasCode", "enableOnBackInvokedCallback",
        "allowNativeHeapPointerTagging", "forceDarkAllowed", "persistent",
        "requiredForAllUsers", "appCategory",
    ]
    for attr_name in application_order:
        value = application_attrs.get(attr_name, application_defaults.get(attr_name))
        if value is not None:
            f.write(f'        android:{attr_name}="{xml_attr(value)}"\n')
    f.write(f'        android:label="{xml_attr(app_label)}"\n')
    f.write('        android:icon="@mipmap/ic_launcher"\n')
    f.write('        android:roundIcon="@mipmap/ic_launcher"\n')
    f.write('        android:networkSecurityConfig="@xml/network_security_config"\n')
    f.write('        android:dataExtractionRules="@xml/data_extraction_rules"\n')
    f.write('        android:fullBackupContent="@xml/backup_rules"\n')
    f.write('        tools:targetApi="35">\n\n')

    for comp, intents, metas, props in components:
        name = comp["name"]
        if not name:
            continue
        ctype = comp["type"]
        exported = comp["exported"]
        if exported is None:
            exported = "true" if intents else "false"
        attrs = comp["attrs"]

        attr_str = f'            android:name="{xml_attr(name)}"\n'
        attr_str += f'            android:exported="{xml_attr(exported)}"'

        optional_attrs = ["theme", "label", "icon", "roundIcon", "logo", "banner",
                         "description", "launchMode", "documentLaunchMode",
                         "taskAffinity", "targetActivity", "parentActivityName",
                         "configChanges", "windowSoftInputMode", "screenOrientation",
                         "permission", "readPermission", "writePermission",
                         "foregroundServiceType", "authorities",
                         "grantUriPermissions", "enabled", "process",
                         "excludeFromRecents", "clearTaskOnLaunch", "stateNotNeeded",
                         "noHistory", "finishOnTaskLaunch", "autoRemoveFromRecents",
                         "hardwareAccelerated", "directBootAware",
                         "supportsPictureInPicture", "alwaysRetainTaskState",
                         "resizeableActivity", "persistableMode", "lockTaskMode",
                         "multiprocess", "singleUser", "stopWithTask",
                         "isolatedProcess", "externalService", "visibleToInstantApps",
                         "turnScreenOn", "showWhenLocked", "allowEmbedded",
                         "canDisplayOnRemoteDevices", "inheritShowWhenLocked",
                         "immersive", "relinquishTaskIdentity",
                         "allowTaskReparenting", "splitName", "requiredAccountType",
                         "restrictedAccountType", "maxRecents", "initOrder",
                         "priority", "order"]
        for a in optional_attrs:
            if a in attrs and attrs[a]:
                attr_str += f'\n            android:{a}="{xml_attr(attrs[a])}"'

        has_children = intents or metas or props

        if has_children:
            f.write(f'        <{ctype}\n{attr_str}>\n')
            for intent in intents:
                f.write('            <intent-filter>\n')
                for action in intent["actions"]:
                    f.write(f'                <action android:name="{xml_attr(action)}" />\n')
                for cat in intent["categories"]:
                    f.write(f'                <category android:name="{xml_attr(cat)}" />\n')
                for data in intent["data"]:
                    if data:
                        d_parts = " ".join(f'android:{k}="{xml_attr(v)}"' for k, v in data.items() if v)
                        f.write(f'                <data {d_parts} />\n')
                f.write('            </intent-filter>\n')
            for meta in metas:
                if meta["resource"]:
                    f.write(f'            <meta-data android:name="{xml_attr(meta["name"])}" android:resource="{xml_attr(meta["resource"])}" />\n')
                elif meta["value"]:
                    f.write(f'            <meta-data android:name="{xml_attr(meta["name"])}" android:value="{xml_attr(meta["value"])}" />\n')
            for prop in props:
                if prop["resource"]:
                    f.write(f'            <property android:name="{xml_attr(prop["name"])}" android:resource="{xml_attr(prop["resource"])}" />\n')
                elif prop["value"]:
                    f.write(f'            <property android:name="{xml_attr(prop["name"])}" android:value="{xml_attr(prop["value"])}" />\n')
            f.write(f'        </{ctype}>\n\n')
        else:
            f.write(f'        <{ctype}\n{attr_str} />\n\n')

    f.write('    </application>\n')
    f.write('</manifest>\n')

print(f"  Generated manifest with {len(components)} components")
PYEOF

echo "[6/6] Building, aligning, and signing..."

cd "$SCRIPT_DIR"
./gradlew assembleRelease -q 2>&1

UNSIGNED="app/build/outputs/apk/release/app-release-unsigned.apk"
if [ ! -f "$UNSIGNED" ]; then
    echo "Error: Build failed."
    ./gradlew assembleRelease 2>&1 | tail -20
    exit 1
fi

PATCHED="$UNSIGNED"
MANIFEST_ID_MAP="${SCRIPT_DIR}/app/build/manifest-resource-id-map.txt"
if [ -s "$MANIFEST_ID_MAP" ]; then
    PATCHED="app/build/outputs/apk/release/app-release-manifest-patched.apk"
    python3 - "$UNSIGNED" "$PATCHED" "$MANIFEST_ID_MAP" "$AAPT2" << 'PYEOF'
import re
import struct
import subprocess
import sys
import zipfile

unsigned_apk, patched_apk, map_path, aapt2 = sys.argv[1:5]

target_ids = {}
with open(map_path) as f:
    for line in f:
        parts = line.strip().split()
        if len(parts) == 2:
            target_ids[parts[0]] = int(parts[1], 16)

dump = subprocess.run(
    [aapt2, "dump", "resources", unsigned_apk],
    capture_output=True, text=True
).stdout

replacements = {}
for line in dump.splitlines():
    m = re.match(r"\s*resource (0x[0-9a-fA-F]+) ([^/]+)/(.+)$", line)
    if not m:
        continue
    key = f"{m.group(2)}/{m.group(3).strip()}"
    if key in target_ids:
        shell_id = int(m.group(1), 16)
        target_id = target_ids[key]
        if shell_id != target_id:
            replacements[shell_id] = target_id

if not replacements:
    print("  No theme id patch needed")
    patched_apk = unsigned_apk
else:
    def read_u8_len(buf, off):
        first = buf[off]
        if first & 0x80:
            return ((first & 0x7F) << 8) | buf[off + 1], off + 2
        return first, off + 1

    def read_u16_len(buf, off):
        first = struct.unpack_from("<H", buf, off)[0]
        if first & 0x8000:
            second = struct.unpack_from("<H", buf, off + 2)[0]
            return ((first & 0x7FFF) << 16) | second, off + 4
        return first, off + 2

    def parse_string_pool(buf, off):
        _, header_size, _ = struct.unpack_from("<HHI", buf, off)
        string_count, style_count, flags, strings_start, _ = struct.unpack_from("<IIIII", buf, off + 8)
        offsets_off = off + header_size
        strings_base = off + strings_start
        is_utf8 = bool(flags & 0x00000100)
        strings = []
        for i in range(string_count):
            string_off = strings_base + struct.unpack_from("<I", buf, offsets_off + i * 4)[0]
            if is_utf8:
                _, p = read_u8_len(buf, string_off)
                byte_len, p = read_u8_len(buf, p)
                strings.append(buf[p:p + byte_len].decode("utf-8", errors="replace"))
            else:
                char_len, p = read_u16_len(buf, string_off)
                byte_len = char_len * 2
                strings.append(buf[p:p + byte_len].decode("utf-16le", errors="replace"))
        return strings

    def patch_manifest_resource_ids(manifest):
        data = bytearray(manifest)
        strings = []
        pos = 8
        patched = []

        while pos + 8 <= len(data):
            chunk_type, header_size, chunk_size = struct.unpack_from("<HHI", data, pos)
            if chunk_size <= 0:
                break

            if chunk_type == 0x0001:
                strings = parse_string_pool(data, pos)
            elif chunk_type == 0x0102 and strings:
                ext_off = pos + 16
                attr_start = struct.unpack_from("<H", data, ext_off + 8)[0]
                attr_size = struct.unpack_from("<H", data, ext_off + 10)[0]
                attr_count = struct.unpack_from("<H", data, ext_off + 12)[0]
                attrs_off = ext_off + attr_start

                for i in range(attr_count):
                    attr_off = attrs_off + i * attr_size
                    name_idx = struct.unpack_from("<I", data, attr_off + 4)[0]
                    if name_idx >= len(strings):
                        continue

                    data_type = data[attr_off + 15]
                    if data_type not in (0x01, 0x02):
                        continue
                    value_off = attr_off + 16
                    current_id = struct.unpack_from("<I", data, value_off)[0]
                    if current_id in replacements:
                        target_id = replacements[current_id]
                        struct.pack_into("<I", data, value_off, target_id)
                        patched.append((current_id, target_id))

            pos += chunk_size

        return bytes(data), patched

    with zipfile.ZipFile(unsigned_apk, "r") as zin, zipfile.ZipFile(patched_apk, "w") as zout:
        for info in zin.infolist():
            data = zin.read(info.filename)
            if info.filename == "AndroidManifest.xml":
                data, patched = patch_manifest_resource_ids(data)
                seen = {}
                for shell_id, target_id in patched:
                    seen[(shell_id, target_id)] = seen.get((shell_id, target_id), 0) + 1
                for (shell_id, target_id), count in seen.items():
                    print(f"  Patched manifest resource id 0x{shell_id:08x} -> 0x{target_id:08x} ({count} refs)")
                missing = set(replacements) - {shell_id for shell_id, _ in patched}
                for shell_id in sorted(missing):
                    print(f"  Warning: manifest resource id 0x{shell_id:08x} not found in manifest attributes")
            zout.writestr(info, data)
PYEOF
fi

OUTPUT_DIR="$(dirname "$TARGET_APK")"
OUTPUT="${OUTPUT_DIR}/${PACKAGE}-shell-release.apk"
$ZIPALIGN -f 4 "$PATCHED" "${OUTPUT}.tmp"
if [ ! -f "$KEYSTORE" ]; then
    echo "  Generating local signing keystore: $KEYSTORE"
    keytool -genkeypair \
        -keystore "$KEYSTORE" \
        -storepass "$KS_PASS" \
        -keypass "$KS_PASS" \
        -alias "$KS_ALIAS" \
        -keyalg RSA \
        -keysize 2048 \
        -validity 10000 \
        -dname "CN=Android Shell, OU=Local Dev, O=Local, L=Local, ST=Local, C=US" \
        >/dev/null
fi
$APKSIGNER sign --ks "$KEYSTORE" --ks-key-alias "$KS_ALIAS" --ks-pass "pass:${KS_PASS}" --key-pass "pass:${KS_PASS}" --out "$OUTPUT" "${OUTPUT}.tmp"
rm -f "${OUTPUT}.tmp"

REPORT="${SCRIPT_DIR}/app/build/manifest-compat-report.txt"
python3 - "$AAPT2" "$TARGET_APK" "$OUTPUT" "$REPORT" << 'PYEOF' || true
import os
import re
import subprocess
import sys

aapt2, original_apk, shell_apk, report_path = sys.argv[1:5]

WATCHED_APP_ATTRS = {
    "theme", "allowBackup", "hardwareAccelerated", "supportsRtl",
    "extractNativeLibs", "usesCleartextTraffic", "resizeableActivity",
    "requestLegacyExternalStorage", "largeHeap", "vmSafeMode",
    "enableOnBackInvokedCallback", "forceDarkAllowed",
}
WATCHED_COMPONENT_ATTRS = {
    "exported", "enabled", "permission", "readPermission", "writePermission",
    "process", "authorities", "grantUriPermissions", "foregroundServiceType",
    "launchMode", "documentLaunchMode", "taskAffinity", "targetActivity",
    "parentActivityName", "configChanges", "windowSoftInputMode",
    "screenOrientation", "theme", "directBootAware",
    "supportsPictureInPicture", "alwaysRetainTaskState", "excludeFromRecents",
    "clearTaskOnLaunch", "stateNotNeeded", "resizeableActivity",
    "persistableMode", "lockTaskMode", "noHistory", "finishOnTaskLaunch",
    "autoRemoveFromRecents", "hardwareAccelerated", "multiprocess",
    "singleUser", "stopWithTask", "isolatedProcess", "externalService",
    "visibleToInstantApps", "turnScreenOn", "showWhenLocked",
    "allowEmbedded", "canDisplayOnRemoteDevices", "inheritShowWhenLocked",
    "immersive", "relinquishTaskIdentity", "allowTaskReparenting",
    "splitName", "requiredAccountType", "restrictedAccountType",
    "maxRecents", "initOrder", "priority", "order",
}

def dump_manifest(apk):
    result = subprocess.run(
        [aapt2, "dump", "xmltree", apk, "--file", "AndroidManifest.xml"],
        capture_output=True, text=True
    )
    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip() or f"aapt2 failed for {apk}")
    return result.stdout.splitlines()

def indent(line):
    return len(line) - len(line.lstrip())

def attr_name(line):
    m = re.search(r'http://schemas.android.com/apk/res/android:([A-Za-z0-9_]+)\(', line)
    return m.group(1) if m else None

def attr_value(line):
    raw = re.search(r'Raw: "([^"]*)"', line)
    if raw:
        return raw.group(1)
    if ")=" not in line:
        return None
    value = line.split(")=", 1)[1].split(" (Raw:", 1)[0].strip()
    return value or None

def direct_attrs(lines, start, parent_indent):
    attrs = {}
    direct_indent = None
    i = start + 1
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        line_indent = indent(line)
        if stripped.startswith("E: ") and line_indent <= parent_indent:
            break
        if stripped.startswith("E: "):
            if direct_indent is None:
                direct_indent = line_indent - 2
        elif stripped.startswith("A: "):
            if direct_indent is None:
                direct_indent = line_indent
            if line_indent == direct_indent:
                name = attr_name(line)
                value = attr_value(line)
                if name and value is not None:
                    attrs[name] = value
        i += 1
    return attrs

def parse_named_child(lines, start, parent_indent, child_type):
    items = {}
    i = start + 1
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        line_indent = indent(line)
        if stripped.startswith("E: ") and line_indent <= parent_indent:
            break
        if re.match(rf"E: {child_type}(?:\s|$)", stripped):
            attrs = direct_attrs(lines, i, line_indent)
            name = attrs.get("name")
            if name:
                items[name] = attrs
        i += 1
    return items

def parse(apk):
    lines = dump_manifest(apk)
    parsed = {"permissions": set(), "features": {}, "application": {}, "components": {}}
    in_application = False
    app_indent = None

    for i, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith("E: uses-permission"):
            attrs = direct_attrs(lines, i, indent(line))
            if attrs.get("name"):
                parsed["permissions"].add(attrs["name"])
        elif stripped.startswith("E: uses-feature"):
            attrs = direct_attrs(lines, i, indent(line))
            key = attrs.get("name") or attrs.get("glEsVersion")
            if key:
                parsed["features"][key] = attrs
        elif stripped.startswith("E: application"):
            in_application = True
            app_indent = indent(line)
            parsed["application"] = direct_attrs(lines, i, app_indent)
        elif in_application:
            if stripped.startswith("E: ") and indent(line) <= app_indent:
                in_application = False
                continue
            m = re.match(r"E: (activity|activity-alias|service|receiver|provider)(?:\s|$)", stripped)
            if not m:
                continue
            attrs = direct_attrs(lines, i, indent(line))
            name = attrs.get("name")
            if not name:
                continue
            key = (m.group(1), name)
            parsed["components"][key] = {
                "attrs": attrs,
                "meta": parse_named_child(lines, i, indent(line), "meta-data"),
                "props": parse_named_child(lines, i, indent(line), "property"),
            }
    return parsed

def compare():
    original = parse(original_apk)
    shell = parse(shell_apk)
    warnings = []

    for permission in sorted(original["permissions"] - shell["permissions"]):
        warnings.append(f"missing uses-permission: {permission}")

    for key, original_feature in sorted(original["features"].items()):
        shell_feature = shell["features"].get(key)
        if shell_feature is None:
            warnings.append(f"missing uses-feature: {key}")
        elif original_feature.get("required") != shell_feature.get("required"):
            warnings.append(
                f"uses-feature {key} required differs: original={original_feature.get('required')} shell={shell_feature.get('required')}"
            )

    for attr in sorted(WATCHED_APP_ATTRS):
        original_value = original["application"].get(attr)
        shell_value = shell["application"].get(attr)
        if original_value is not None and shell_value != original_value:
            warnings.append(f"application @{attr} differs: original={original_value} shell={shell_value}")

    for key, original_component in sorted(original["components"].items()):
        shell_component = shell["components"].get(key)
        label = f"{key[0]} {key[1]}"
        if shell_component is None:
            warnings.append(f"missing component: {label}")
            continue

        for attr in sorted(WATCHED_COMPONENT_ATTRS):
            original_value = original_component["attrs"].get(attr)
            shell_value = shell_component["attrs"].get(attr)
            if original_value is not None and shell_value != original_value:
                warnings.append(f"{label} @{attr} differs: original={original_value} shell={shell_value}")

        for meta_name, meta_attrs in sorted(original_component["meta"].items()):
            shell_meta = shell_component["meta"].get(meta_name)
            if shell_meta is None:
                warnings.append(f"{label} missing meta-data: {meta_name}")
                continue
            for attr in ("value", "resource"):
                if meta_attrs.get(attr) is not None and shell_meta.get(attr) != meta_attrs.get(attr):
                    warnings.append(
                        f"{label} meta-data {meta_name} @{attr} differs: original={meta_attrs.get(attr)} shell={shell_meta.get(attr)}"
                    )

        for prop_name, prop_attrs in sorted(original_component["props"].items()):
            shell_prop = shell_component["props"].get(prop_name)
            if shell_prop is None:
                warnings.append(f"{label} missing property: {prop_name}")
                continue
            for attr in ("value", "resource"):
                if prop_attrs.get(attr) is not None and shell_prop.get(attr) != prop_attrs.get(attr):
                    warnings.append(
                        f"{label} property {prop_name} @{attr} differs: original={prop_attrs.get(attr)} shell={shell_prop.get(attr)}"
                    )

    return warnings

warnings = compare()
os.makedirs(os.path.dirname(report_path), exist_ok=True)
with open(report_path, "w") as report:
    report.write("Manifest compatibility report\n")
    report.write(f"Original: {original_apk}\n")
    report.write(f"Shell:    {shell_apk}\n\n")
    if warnings:
        report.write("Warnings:\n")
        for warning in warnings:
            report.write(f"- {warning}\n")
    else:
        report.write("No compatibility gaps detected in the watched manifest surface.\n")

if warnings:
    print(f"  Manifest compatibility report: {report_path} ({len(warnings)} warnings)")
else:
    print(f"  Manifest compatibility report: {report_path} (clean)")
PYEOF

echo ""
echo "Done! Output: $OUTPUT"
echo "Size: $(du -h "$OUTPUT" | cut -f1)"
echo ""
echo "Install: adb install -r \"$OUTPUT\""
