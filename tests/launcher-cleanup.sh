#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_parent="$(cd "${TMPDIR:-/tmp}" && pwd)"
test_dir="$(mktemp -d "${test_parent}/netray-launcher-test.XXXXXX")"
[[ "$test_dir" == "$test_parent"/netray-launcher-test.* ]] || exit 1
trap 'rm -rf -- "$test_dir"' EXIT
mkdir -p "$test_dir/payload/cli"
cat > "$test_dir/payload/lune" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$(dirname "$0")" > "$NETRAY_TEST_EXTRACTED"
exit "$NETRAY_TEST_EXIT"
STUB
chmod +x "$test_dir/payload/lune"
touch "$test_dir/payload/cli/netray.luau"
tar -czf "$test_dir/payload.tar.gz" -C "$test_dir/payload" .
BASE64_PAYLOAD="$(base64 < "$test_dir/payload.tar.gz")"
LAUNCHER_PATH="$test_dir/launcher"
# Exercise the actual launcher template, without packaging a real Lune binary.
template="$(sed -n '/^cat > .* <<EOF$/,/^EOF$/p' "$repo_root/scripts/package-unix-cli.sh" | tr -d '\r')"
[[ -n "$template" ]] || exit 1
eval "$template"
chmod +x "$LAUNCHER_PATH"
export NETRAY_TEST_EXTRACTED="$test_dir/extracted-path"
for expected in 0 17; do
    export NETRAY_TEST_EXIT="$expected"
    actual=0
    "$LAUNCHER_PATH" compile example.idl || actual=$?
    [[ "$actual" == "$expected" ]]
    extracted="$(cat "$NETRAY_TEST_EXTRACTED")"
    [[ -n "$extracted" && ! -e "$extracted" ]]
done
echo 'PASS Unix launcher cleanup and exit status'
