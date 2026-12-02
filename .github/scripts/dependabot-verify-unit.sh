#!/usr/bin/env bash
# 検証5: lockfile の照合を、偽の gh で確かめる(ubuntu の awk と macOS の awk の両方で)
set -euo pipefail
d=$(mktemp -d)
cat > "$d/base.lock" <<'L'
version: 'v0.0.3'
workflows:
    '.github/workflows/ci.yaml':
        - 'a/one@v0'
dependencies:
    'a/one@v0':
        ref: 'v0'
        commit: 'sha1-0000000000000000000000000000000000000000'
        owner_id: 1
        repo_id: 1
    'a/same@v9':
        ref: 'v9'
        commit: 'sha1-9999999999999999999999999999999999999999'
        owner_id: 1
        repo_id: 9
L
cat > "$d/head.lock" <<'L'
version: 'v0.0.3'
workflows:
    '.github/workflows/ci.yaml':
        - 'a/one@v1'
dependencies:
    'a/one@v1':
        ref: 'v1'
        commit: 'sha1-1111111111111111111111111111111111111111'
        owner_id: 1
        repo_id: 1
    'a/same@v9':
        ref: 'v9'
        commit: 'sha1-9999999999999999999999999999999999999999'
        owner_id: 1
        repo_id: 9
    'a/two/sub@v2':
        ref: 'v2'
        commit: 'sha1-2222222222222222222222222222222222222222'
        owner_id: 1
        repo_id: 2
    'aquasecurity/three@abcabcabcabcabcabcabcabcabcabcabcabcabca':
        ref: 'v3'
        commit: 'sha1-abcabcabcabcabcabcabcabcabcabcabcabcabca'
        owner_id: 1
        repo_id: 3
L
export D=$d GH_REPO=x/y
src=$(sed '/^case \${1:-} in/,$d' "$(dirname "$0")/dependabot-verify.sh")
out=$(bash -c "$src"'
gh() {
	case "$*" in
	*"actions.lock?ref=BASE"*) cat "$D/base.lock" ;;
	*"actions.lock?ref=HEAD"*) cat "$D/head.lock" ;;
	*"repos/a/one/commits/v1"*) echo 1111111111111111111111111111111111111111 ;;
	*"repos/a/two/commits/v2"*) echo 5555555555555555555555555555555555555555 ;;
	*) return 1 ;;
	esac
}
check_lock BASE HEAD')
echo "$out" | jq -c '.[] | {key, result}'
test "$(echo "$out" | jq -c '[.[] | [.key, .result]] | sort')" = '[["a/one@v1","match"],["a/two/sub@v2","mismatch"],["aquasecurity/three@abcabcabcabcabcabcabcabcabcabcabcabcabca","unverifiable"]]'
echo "lock の照合: 期待どおり"
