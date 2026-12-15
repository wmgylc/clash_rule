#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

test -f deploy.sh
test -x deploy.sh
bash -n deploy.sh test.sh

python3 - <<'PY'
from pathlib import Path
import re
import sys

root = Path(".")
rule_ini = root / "rule.ini"
assert rule_ini.is_file(), "missing rule.ini"
ini_lines = rule_ini.read_text(encoding="utf-8").splitlines()

rulesets: list[tuple[str, str]] = []
groups: list[tuple[str, str]] = []
flags: dict[str, str] = {}

for lineno, raw in enumerate(ini_lines, 1):
    line = raw.strip()
    if not line or line.startswith(";"):
        continue
    if line.startswith("ruleset="):
        body = line[len("ruleset="):]
        assert "," in body, f"rule.ini:{lineno}: invalid ruleset line"
        group, target = body.split(",", 1)
        rulesets.append((group.strip(), target.strip()))
    elif line.startswith("custom_proxy_group="):
        body = line[len("custom_proxy_group="):]
        parts = body.split("`", 2)
        assert len(parts) == 3, f"rule.ini:{lineno}: invalid custom_proxy_group line"
        groups.append((parts[0].strip(), body))
    elif "=" in line:
        k, v = line.split("=", 1)
        flags[k.strip()] = v.strip()
    else:
        raise AssertionError(f"rule.ini:{lineno}: unrecognized directive: {line}")

assert flags.get("enable_rule_generator") == "true", "enable_rule_generator must be true"
assert flags.get("overwrite_original_rules") == "true", "overwrite_original_rules must be true"

# Check no duplicate rulesets or proxy group names
seen_targets: set[str] = set()
for _, target in rulesets:
    assert target not in seen_targets, f"duplicate ruleset target: {target}"
    seen_targets.add(target)

seen_groups: set[str] = set()
for name, _ in groups:
    assert name not in seen_groups, f"duplicate custom_proxy_group: {name}"
    seen_groups.add(name)

# Check all local repo files referenced via raw.githubusercontent.com exist
raw_prefix = "https://raw.githubusercontent.com/wmgylc/clash_rule/main/"
for _, target in rulesets:
    check_target = target.removeprefix("clash-classic:")
    if check_target.startswith(raw_prefix):
        rel = check_target[len(raw_prefix):]
        p = root / rel
        assert p.is_file() and p.stat().st_size > 0, f"referenced rule file missing or empty: {rel}"

# Check rule list files syntax & no duplicate lines
valid_rule_types = {
    "DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DOMAIN-REGEX", "DOMAIN-WILDCARD",
    "GEOSITE", "GEOIP", "IP-CIDR", "IP-CIDR6", "SRC-IP-CIDR",
    "DST-PORT", "SRC-PORT", "PROCESS-NAME", "RULE-SET",
}
rule_files = [
    "custom_warp.txt",
    "custom_direct.txt",
    "custom_proxy.list",
    "custom_reject.list",
    "direct_fork_ios_rule_script.list",
    "jav_porn.list",
    "passkey.list",
]
for fname in rule_files:
    seen_rules: set[str] = set()
    non_empty = 0
    for lineno, raw in enumerate((root / fname).read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#") or line.startswith(";"):
            continue
        non_empty += 1
        assert "," in line, f"{fname}:{lineno}: missing comma in rule {line!r}"
        rtype = line.split(",", 1)[0].strip()
        assert rtype in valid_rule_types, f"{fname}:{lineno}: unsupported rule type {rtype!r}"
        assert line not in seen_rules, f"{fname}:{lineno}: duplicate rule {line!r}"
        seen_rules.add(line)
    assert non_empty > 0, f"{fname}: must contain at least one rule"

# Check custom_warp invariants
warp_rules = {
    line.strip()
    for line in (root / "custom_warp.txt").read_text(encoding="utf-8").splitlines()
    if line.strip() and not line.strip().startswith("#")
}
assert "GEOSITE,google-gemini" in warp_rules, "custom_warp.txt missing GEOSITE,google-gemini"
assert "DOMAIN,webchannel-robinfrontend-pa.googleapis.com" in warp_rules, "custom_warp.txt missing iOS backend"
assert "DOMAIN-SUFFIX,gstatic.com" in warp_rules, "custom_warp.txt missing DOMAIN-SUFFIX,gstatic.com"
assert "DOMAIN-KEYWORD,google" not in warp_rules, "custom_warp.txt must not add bare DOMAIN-KEYWORD,google"

# Check rule ordering invariants in rule.ini
def find_idx(substr: str) -> int:
    for idx, (_, t) in enumerate(rulesets):
        if substr in t:
            return idx
    raise AssertionError(f"missing ruleset matching {substr!r}")

idx_warp = find_idx("custom_warp.txt")
for later in ("custom_proxy.list", "jav_porn.list", "GoogleCN.list", "Custom_Proxy.list", "ai.conf", "YouTube.list"):
    assert idx_warp < find_idx(later), f"custom_warp.txt must appear before {later}"

idx_yt = find_idx("YouTube.list")
idx_fcm = find_idx("GoogleFCM.list")
idx_google = find_idx("/Google/Google.list")
idx_media = find_idx("GlobalMedia.list")
assert idx_yt < idx_fcm < idx_google < idx_media, "order must stay YouTube < GoogleFCM < Google < GlobalMedia"

for substr in ("GoogleFCM.list", "/Google/Google.list", "custom_warp.txt"):
    grp = rulesets[find_idx(substr)][0]
    assert grp == "🛡️ WARP节点", f"{substr} must target 🛡️ WARP节点, got {grp!r}"

assert rulesets[-1] == ("♻️ 国别故障转移", "[]FINAL"), "FINAL rule must be last and target ♻️ 国别故障转移"

failover = dict(groups)["♻️ 国别故障转移"]
assert "[]vps 节点`[]🛡️ WARP节点`[]📶 电信节点" in failover, "outer failover prefix order broken"

print(f"OK: validated {len(rulesets)} rulesets, {len(groups)} groups, and {len(rule_files)} rule files.")
PY
