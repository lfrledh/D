#!/bin/bash
# Standalone probe. Only the throwaway executable sees the random resource index.
set -euo pipefail
bin="$1"
temp="$2"
root="$(mktemp -d "$temp/declared.XXXXXXXX")"
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root/home" "$root/files" "$root/modules"
# SwiftPM can revalidate the module without rewriting an unchanged object.
# Never link a stale runtime to the probe. Build a matching module and object
# together outside SwiftPM's shared cache if timestamps disagree.
runtime="$bin/DRuntime.o"
if [[ -f "$bin/DInference.o" && "$bin/DInference.o" -nt "$runtime" ]]; then
    sources="$(cd "$(dirname "$0")/../../Sources/DRuntime" && pwd)"
    runtime="$root/modules/DRuntime.o"
    swiftc -swift-version 6 -parse-as-library -DDEBUG -DSWIFT_PACKAGE -enable-testing \
        -module-name DRuntime -I "$bin" -whole-module-optimization \
        -emit-module -emit-module-path "$root/modules/DRuntime.swiftmodule" \
        -emit-object "$sources"/*.swift -o "$runtime"
fi
for object in "$runtime" "$bin/libDWorkbench.a"; do
    if [[ ! -f "$bin/DInference.o" || ! -f "$object" || "$bin/DInference.o" -nt "$object" ]]; then
        echo "Build the matching DRuntime and DWorkbench test targets before running this probe." >&2
        exit 1
    fi
done
cp -R "$bin/UI_DWorkbench.bundle" "$bin/DPlatform_DLanguageResources.bundle" "$root/"
python3 -B - "$root" <<'PY'
import hashlib, json, os, pathlib, sys, uuid
root = pathlib.Path(sys.argv[1])
rows, engines = [], []
for task in ["text.generate","image.generate","video.generate","music.generate","speech.generate","audio.pitch"]:
    key, engine = uuid.uuid4().hex, uuid.uuid4().hex
    data = uuid.uuid4().bytes
    path = root / "files" / key
    path.mkdir()
    (path / "data").write_bytes(data)
    inputs = {"prompt": {"required": True}}
    params = {"seed": 42}
    output = {"format":"test"}
    if task == "text.generate":
        inputs = {"prompt":{"required":False},"messages":{"required":False,"maximum":128}}
        inputs["images"] = {"required":False,"maximum":8}
        if os.environ.get("D_TEST_CHAT_NO_SEED") == "1":
            params.pop("seed")
        params.update(maximumPromptTokens=4096,maximumOutput=128)
    if task in ["image.generate","video.generate"]:
        params.update(width=320, height=180)
    if task == "video.generate":
        inputs.update(firstFrame={"required":False},lastFrame={"required":False})
        params.update(frameRate=24, frameCount=24)
        output = {"audio":False}
    if task == "audio.pitch":
        inputs = {"audio":{"required":True}}
    if task == "speech.generate":
        inputs = {"text":{"required":True}}
    if task in ["speech.generate","music.generate"]:
        output = {"channels":2,"sampleRate":48000}
        params["durationSeconds"] = 1
    fields = [{"id":k, "type":"seed" if k=="seed" else "integer", "default":v, "group":"basic",
               "helpKey":"option"} for k,v in params.items()]
    rows.append(dict(id=key,repository="local/probe",revision=hashlib.sha1(data).hexdigest(),
        files=[dict(path="data",size=len(data),sha256=hashlib.sha256(data).hexdigest())],
        display=dict(family="Random",name=key,precision="test",purposeKey="purpose"),
        engine=dict(id=engine,minVersion=1,config={}),
        tasks=[dict(task=task,inputs=inputs,output=output,parameters=fields)],
        memory={"peak":128}, residency=["full","low"],preparation=[],offered=True,verification=["test"]))
    if task == "video.generate":
        rows[-1]["manualLowMemoryMethod"] = "layered"
    engines.append(dict(id=engine,version=1,mode="native",tasks=[task],converters={}))
index = root / "UI_DWorkbench.bundle/Contents/Resources/declared-engine-index.json"
assert index.is_file() and index.resolve().is_relative_to(root.resolve())
index.write_text(json.dumps(dict(engines=engines,models=rows)))
index.with_name("archived-chat-declarations.json").write_text(json.dumps([rows[0]]))
PY
swiftc -swift-version 6 -parse-as-library -DDEBUG -I "$root/modules" -I "$bin" -F "$bin" \
    "$(dirname "$0")/declared-workbench.swift" "$bin/libDWorkbench.a" "$runtime" \
    -lz -lc++ -Xlinker -dead_strip -o "$root/Probe"
for mode in create reopen; do
    HOME="$root/home" CFFIXED_USER_HOME="$root/home" "$root/Probe" "$root" "$3" "$mode"
done
python3 - "$root/UI_DWorkbench.bundle/Contents/Resources/declared-engine-index.json" <<'PYREV'
import json,sys,pathlib
p = pathlib.Path(sys.argv[1])
index = json.loads(p.read_text())
index['models'][0]['revision'] = 'c4' * 20
p.write_text(json.dumps(index))
PYREV
HOME="$root/home" CFFIXED_USER_HOME="$root/home" "$root/Probe" "$root" "$3" revised
# Start a fresh process with no engines or models in this isolated resource.
printf '{"models":[],"engines":[]}' > "$root/UI_DWorkbench.bundle/Contents/Resources/declared-engine-index.json"
HOME="$root/home" CFFIXED_USER_HOME="$root/home" "$root/Probe" "$root" "$3" removed
# The only edits are to the throwaway resource copy above. A catalog error
# must not prevent the registry from providing editors for saved projects.
printf '{}' > "$root/UI_DWorkbench.bundle/Contents/Resources/release-model-catalog.json"
HOME="$root/home" CFFIXED_USER_HOME="$root/home" "$root/Probe" "$root" "$3" corrupt-index
