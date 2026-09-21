#!/usr/bin/env bash
# Converts the project to UPS (User-Provided Service) mode for failover region deployment:
#   1. mta.yaml  — detects *-db-deployer and *-db modules by suffix, comments out the
#                  deployer, renames *-db → *-db-ups everywhere, fixes resource type
#   2. package.json — merges pool settings into cds.requires.db (and [production].db if present)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MTA_FILE="$ROOT/mta.yaml"
PKG_FILE="$ROOT/package.json"

# ── 1. Convert mta.yaml ───────────────────────────────────────────────────────

# Detect *-db-deployer and *-db names by suffix (2-space indent top-level list items)
DB_DEPLOYER=$(grep -E '^  - name:.*-db-deployer\s*$' "$MTA_FILE" | head -1 | sed 's/.*name: *//' | tr -d '[:space:]') || true
DB_RES=$(grep -E '^  - name:.*-db\s*$' "$MTA_FILE" | grep -v '\-db-ups' | grep -v '\-db-deployer' | head -1 | sed 's/.*name: *//' | tr -d '[:space:]') || true

if [[ -z "$DB_RES" ]]; then
  echo "ERROR: Could not find a *-db module/resource in mta.yaml" >&2
  exit 1
fi

DB_UPS_RES="${DB_RES}-ups"

echo "DB deployer : ${DB_DEPLOYER:-(none)}  →  (commented out)"
echo "DB resource : $DB_RES  →  $DB_UPS_RES"

python3 - "$MTA_FILE" "$DB_DEPLOYER" "$DB_RES" "$DB_UPS_RES" <<'PYEOF'
import sys, re

mta_file    = sys.argv[1]
db_deployer = sys.argv[2]   # may be empty string
db_res      = sys.argv[3]
db_ups_res  = sys.argv[4]

with open(mta_file) as f:
    lines = f.readlines()

def top_level_name(line):
    m = re.match(r'^  - name:\s+(\S+)\s*$', line)
    return m.group(1) if m else None

# ── First pass ────────────────────────────────────────────────────────────────
out = []
i = 0
while i < len(lines):
    line = lines[i]

    # Comment out the *-db-deployer module block
    if db_deployer and top_level_name(line) == db_deployer:
        block = [line]
        j = i + 1
        while j < len(lines) and not re.match(r'^  - ', lines[j]):
            block.append(lines[j])
            j += 1
        for bl in block:
            out.append('' + '\n' if bl.strip() == '' else '  # ' + bl.lstrip())
        i = j
        continue

    # Remove deployed-after entries referencing the db-deployer
    if db_deployer and re.match(r'^\s+deployed-after:\s*$', line):
        block = [line]
        j = i + 1
        while j < len(lines) and re.match(r'^\s+-\s+', lines[j]):
            block.append(lines[j])
            j += 1
        remaining = [l for l in block[1:] if db_deployer not in l]
        if not remaining:
            i = j
            continue
        out.append(block[0])
        out.extend(remaining)
        i = j
        continue

    # Rename *-db references to *-db-ups
    escaped = re.escape(db_res)
    line = re.sub(r'^(\s+- name:\s+)' + escaped + r'(\s*)$',
                  lambda m: m.group(1) + db_ups_res + m.group(2), line)
    line = re.sub(r'^(  - name:\s+)' + escaped + r'(\s*)$',
                  lambda m: m.group(1) + db_ups_res + m.group(2), line)
    out.append(line)
    i += 1

# ── Second pass: fix type + comment out parameters for *-db-ups resource ──────
result = []
in_db_ups = False
skip_params = False
for line in out:
    if top_level_name(line) == db_ups_res:
        in_db_ups = True
        skip_params = False
        result.append(line)
        continue
    if in_db_ups:
        if re.match(r'^  - ', line):
            in_db_ups = False
            skip_params = False
        else:
            if re.match(r'^\s+type:\s+', line) and not line.strip().startswith('#'):
                if line.split('type:')[1].strip() != 'org.cloudfoundry.existing-service':
                    result.append(re.sub(r'(type:\s+).*', r'\1org.cloudfoundry.existing-service', line))
                    continue
            if re.match(r'^\s+parameters:\s*$', line):
                skip_params = True
            if skip_params:
                if line.strip() == '':
                    skip_params = False
                    result.append(line)
                else:
                    result.append(line if line.strip().startswith('#') else '  # ' + line.lstrip())
                continue
    result.append(line)

with open(mta_file, 'w') as f:
    f.writelines(result)

print('✓ mta.yaml updated')
PYEOF

# ── 2. Merge pool settings into package.json ──────────────────────────────────

python3 - "$PKG_FILE" <<'PYEOF'
import sys, json

pkg_file = sys.argv[1]
with open(pkg_file) as f:
    pkg = json.load(f)

POOL = {"max": 10, "acquireTimeoutMillis": 5000}

def deep_merge(target, source):
    for k, v in source.items():
        if isinstance(v, dict) and isinstance(target.get(k), dict):
            deep_merge(target[k], v)
        else:
            target[k] = v

# Always merge pool into cds.requires.db
pkg.setdefault('cds', {}).setdefault('requires', {}).setdefault('db', {})
deep_merge(pkg['cds']['requires']['db'], {'pool': POOL})

# If [production].db node exists, inject pool there too
prod_db = pkg.get('cds', {}).get('requires', {}).get('[production]', {}).get('db')
if prod_db is not None:
    deep_merge(prod_db, {'pool': POOL})
    print('  → also merging pool into cds.requires.[production].db')

with open(pkg_file, 'w') as f:
    json.dump(pkg, f, indent=2)
    f.write('\n')

print('✓ package.json updated')
PYEOF
