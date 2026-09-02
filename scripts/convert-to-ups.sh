#!/usr/bin/env bash
# Converts mta.yaml from managed HDI container deployment to UPS (User-Provided Service) mode.
# - Comments out the *-db-deployer module
# - Renames the -db resource to -db-ups (org.cloudfoundry.existing-service)
# - Updates all references from -db to -db-ups
# - Removes deployed-after constraint that referenced db-deployer

set -euo pipefail

MTA_FILE="${1:-mta.yaml}"

if [[ ! -f "$MTA_FILE" ]]; then
  echo "ERROR: $MTA_FILE not found"
  exit 1
fi

echo "Converting $MTA_FILE to UPS version..."

# Detect app prefix by extracting the ID field (e.g. "big-repo")
APP_ID=$(grep '^ID:' "$MTA_FILE" | awk '{print $2}' | tr -d '"')
if [[ -z "$APP_ID" ]]; then
  echo "ERROR: Could not detect app ID from $MTA_FILE"
  exit 1
fi

DB_MODULE="${APP_ID}-db-deployer"
DB_RESOURCE="${APP_ID}-db"
DB_UPS_RESOURCE="${APP_ID}-db-ups"

echo "  App ID        : $APP_ID"
echo "  DB deployer   : $DB_MODULE"
echo "  DB resource   : $DB_RESOURCE  ->  $DB_UPS_RESOURCE"

python3 - "$MTA_FILE" "$DB_MODULE" "$DB_RESOURCE" "$DB_UPS_RESOURCE" <<'PYEOF'
import sys
import re

mta_file   = sys.argv[1]
db_module  = sys.argv[2]   # e.g. big-repo-db-deployer
db_res     = sys.argv[3]   # e.g. big-repo-db
db_ups_res = sys.argv[4]   # e.g. big-repo-db-ups

with open(mta_file, "r") as f:
    lines = f.readlines()

out = []
i = 0
while i < len(lines):
    line = lines[i]

    # ── 1. Comment out the db-deployer module block ─────────────────────────
    # Detect the start: "  - name: <db_module>" (2-space indent list item)
    if re.match(r'^  - name:\s+' + re.escape(db_module) + r'\s*$', line):
        # Walk forward until the next sibling module ("  - name:") or end of modules
        block = [line]
        j = i + 1
        while j < len(lines):
            nxt = lines[j]
            # Another top-level list item at same indent level signals end of block
            if re.match(r'^  - ', nxt):
                break
            block.append(nxt)
            j += 1
        # Emit every line in the block prefixed with "# "
        for bl in block:
            if bl.strip() == "":
                out.append(bl)          # keep blank lines as-is
            else:
                out.append("  # " + bl.lstrip())
        i = j
        continue

    # ── 2. Remove deployed-after referencing the db-deployer ────────────────
    # Match "    deployed-after:" block and skip lines that reference db_module
    if re.match(r'^\s+deployed-after:\s*$', line):
        block = [line]
        j = i + 1
        while j < len(lines) and re.match(r'^\s+-\s+', lines[j]):
            block.append(lines[j])
            j += 1
        # Drop the whole deployed-after block if it only mentions db_module
        refs = [l for l in block[1:] if db_module not in l]
        if not refs:
            # Entire block was just the db_module reference — drop it
            i = j
            continue
        else:
            # Keep non-db_module entries
            out.append(block[0])
            out.extend(refs)
            i = j
            continue

    # ── 3. Rename -db resource reference to -db-ups (in requires lists) ─────
    # "      - name: big-repo-db" (6-space indent inside requires)
    line = re.sub(
        r'^(\s+- name:\s+)' + re.escape(db_res) + r'(\s*)$',
        lambda m: m.group(1) + db_ups_res + m.group(2),
        line
    )

    # ── 4. Rename the -db resource definition to -db-ups ────────────────────
    # "  - name: big-repo-db" (2-space top-level list item)
    line = re.sub(
        r'^(  - name:\s+)' + re.escape(db_res) + r'(\s*)$',
        lambda m: m.group(1) + db_ups_res + m.group(2),
        line
    )

    # ── 5. Change type of the -db resource to existing-service ──────────────
    # This line follows immediately after the renamed resource definition.
    # We track state: after seeing the resource definition we watch for "type:"
    out.append(line)
    i += 1
    continue

# Post-process: for the resource block that is now named -db-ups,
# replace its type with org.cloudfoundry.existing-service and comment out
# any parameters block (service: hana / hdi-container).
result = []
in_db_resource = False
param_depth = 0
j = 0
while j < len(result := out):
    break  # placeholder — do second pass below

result = []
in_db_resource = False
skip_params = False
j = 0
while j < len(out):
    line = out[j]

    # Detect entry into the renamed resource block
    if re.match(r'^  - name:\s+' + re.escape(db_ups_res) + r'\s*$', line):
        in_db_resource = True
        result.append(line)
        j += 1
        continue

    if in_db_resource:
        # End of this resource block = next top-level list item
        if re.match(r'^  - ', line):
            in_db_resource = False
            skip_params = False
        else:
            # Replace type line
            if re.match(r'^\s+type:\s+', line) and not line.strip().startswith('#'):
                current_type = line.split('type:')[1].strip()
                if current_type != 'org.cloudfoundry.existing-service':
                    result.append(re.sub(r'(type:\s+).*', r'\1org.cloudfoundry.existing-service', line))
                    j += 1
                    continue
            # Comment out parameters block (hana/hdi-container specific)
            if re.match(r'^\s+parameters:\s*$', line):
                skip_params = True
            if skip_params:
                if line.strip() == "":
                    skip_params = False
                    result.append(line)
                else:
                    result.append("  # " + line.lstrip() if not line.strip().startswith('#') else line)
                j += 1
                continue

    result.append(line)
    j += 1

with open(mta_file, "w") as f:
    f.writelines(result)

print("Done.")
PYEOF

echo "Conversion complete. Review $MTA_FILE before building."
