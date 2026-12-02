#!/usr/bin/env bats
# Checks on the Noctalia defaults the image ships.
#
# Run with: bats tests/template/noctalia-defaults_test.bats

SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"
DEFAULTS="${SCRIPT_DIR}/../../custom/files/etc/xdg/noctalia/10-omadora.toml"

@test "noctalia-defaults: the lock screen accepts a fingerprint" {
	awk '/^\[lockscreen\]$/ {in_section=1; next} /^\[/ {in_section=0} in_section && /^fingerprint = true$/ {found=1} END {exit !found}' "${DEFAULTS}"
}

@test "noctalia-defaults: noctalia accepts the file without warnings" {
	command -v noctalia >/dev/null || skip "noctalia is not installed"
	run noctalia config validate "${DEFAULTS}"
	[ "$status" -eq 0 ]
	[[ "$output" != *"WARN"* ]]
}
