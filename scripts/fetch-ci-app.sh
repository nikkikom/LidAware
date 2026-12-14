#!/bin/bash
# Called by release.sh inside a fresh temporary directory. Never run downloaded code.
set -euo pipefail
repo=nikkikom/LidAware
run=$1
sha=$2
[[ "$run" =~ ^[0-9]+$ && "$sha" =~ ^[0-9a-f]{40}$ ]] || exit 2
metadata=$(gh api "repos/$repo/actions/runs/$run" --jq '[.path,.event,.head_repository.full_name,.head_branch,.head_sha,.conclusion] | join(" ")')
if [ "$metadata" != ".github/workflows/ci.yml push $repo main $sha success" ]; then
    echo "Expected a successful push build of $repo main at $sha. Got $metadata" >&2
    exit 1
fi
name="LidAware-arm64-adhoc-$sha"
gh api "repos/$repo/actions/runs/$run/artifacts" > artifacts.json
read -r id digest < <(python3 - "$name" <<'PY'
import json, sys
with open('artifacts.json') as f:
    artifact, = [a for a in json.load(f)['artifacts'] if a['name'] == sys.argv[1] and not a['expired']]
print(artifact['id'], artifact['digest'])
PY
)
[[ "$id" =~ ^[0-9]+$ && "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || exit 1
gh api "repos/$repo/actions/artifacts/$id/zip" > artifact.zip
test "sha256:$(shasum -a 256 artifact.zip | awk '{print $1}')" = "$digest"
unzip -p artifact.zip commit.txt | grep -Fxq "$sha"
unzip -p artifact.zip LidAware-arm64.zip > app.zip
test "$(unzip -p artifact.zip LidAware-arm64.zip.sha256)" = "$(shasum -a 256 app.zip | awk '{print $1}')  LidAware-arm64.zip"
# Extract only the expected files as regular files. Reject links and extra payloads.
python3 - <<'PY'
import pathlib, stat, zipfile
base = 'LidAware.app/Contents/'
expected = {base + path for path in [
    'MacOS/LidAware', 'MacOS/LidAwareHelper', 'Info.plist', '_CodeSignature/CodeResources',
    'Library/LaunchDaemons/io.github.nikkikom.lidaware.helper.plist', 'Resources/AppIcon.icns',
    'Resources/en.lproj/Localizable.strings', 'Resources/ru.lproj/Localizable.strings']}
with zipfile.ZipFile('app.zip') as archive:
    for item in archive.infolist():
        if item.is_dir() or item.filename.startswith('__MACOSX/'):
            continue
        if item.filename not in expected or stat.S_ISLNK(item.external_attr >> 16):
            raise SystemExit('Unexpected CI bundle entry: ' + item.filename)
        expected.remove(item.filename)
        path = pathlib.Path(item.filename)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(archive.read(item))
        if path.parent.name == 'MacOS':
            path.chmod(0o755)
if expected:
    raise SystemExit('Incomplete CI bundle')
PY
echo "Verified GitHub artifact $id ($digest) from run $run at $sha"
