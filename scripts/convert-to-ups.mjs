#!/usr/bin/env node
// Converts the project to UPS (User-Provided Service) mode for failover region deployment:
//   1. mta.yaml  — detects *-db-deployer and *-db modules by suffix, comments out the
//                  deployer, renames *-db → *-db-ups everywhere, fixes resource type
//   2. package.json — merges UPS-specific CDS db config (hana pool settings)

import { readFileSync, writeFileSync } from 'fs';
import { join, dirname } from 'path';
import { fileURLToPath } from 'url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const ROOT = join(__dirname, '..');

// ── 1. Convert mta.yaml ───────────────────────────────────────────────────────

const mtaPath = join(ROOT, 'mta.yaml');
const lines = readFileSync(mtaPath, 'utf8').split('\n');

// Detect module/resource names by suffix rather than relying on APP_ID prefix.
// A top-level list item is "  - name: <value>" (exactly 2-space indent).
const topLevelName = line => { const m = line.match(/^  - name:\s+(\S+)\s*$/); return m ? m[1] : null; };

const DB_DEPLOYER = lines.map(topLevelName).find(n => n?.endsWith('-db-deployer'));
const DB_RES      = lines.map(topLevelName).find(n => n?.endsWith('-db') && !n.endsWith('-db-ups'));

if (!DB_RES) { console.error('ERROR: Could not find a *-db module/resource in mta.yaml'); process.exit(1); }

const DB_UPS_RES = DB_RES + '-ups';

console.log(`DB deployer : ${DB_DEPLOYER ?? '(none)'}  →  (commented out)`);
console.log(`DB resource : ${DB_RES}  →  ${DB_UPS_RES}`);

// ── First pass ────────────────────────────────────────────────────────────────
const out = [];
let i = 0;
while (i < lines.length) {
  const line = lines[i];

  // Comment out the *-db-deployer module block
  if (DB_DEPLOYER && topLevelName(line) === DB_DEPLOYER) {
    const block = [line];
    let j = i + 1;
    while (j < lines.length && !/^  - /.test(lines[j])) { block.push(lines[j]); j++; }
    for (const bl of block) out.push(bl.trim() === '' ? '' : `  # ${bl.trimStart()}`);
    i = j;
    continue;
  }

  // Remove deployed-after entries that reference the db-deployer
  if (DB_DEPLOYER && /^\s+deployed-after:\s*$/.test(line)) {
    const block = [line];
    let j = i + 1;
    while (j < lines.length && /^\s+-\s+/.test(lines[j])) { block.push(lines[j]); j++; }
    const remaining = block.slice(1).filter(l => !l.includes(DB_DEPLOYER));
    if (remaining.length === 0) { i = j; continue; }
    out.push(block[0], ...remaining);
    i = j;
    continue;
  }

  // Rename all *-db references to *-db-ups (requires list entries and top-level definitions)
  const renamed = line
    .replace(new RegExp(`^(\\s+- name:\\s+)${escRe(DB_RES)}(\\s*)$`), `$1${DB_UPS_RES}$2`)
    .replace(new RegExp(`^(  - name:\\s+)${escRe(DB_RES)}(\\s*)$`),   `$1${DB_UPS_RES}$2`);
  out.push(renamed);
  i++;
}

// ── Second pass: fix type + comment out parameters for the *-db-ups resource ─
const result = [];
let inDbUps = false, skipParams = false;
for (const line of out) {
  if (topLevelName(line) === DB_UPS_RES) {
    inDbUps = true; skipParams = false; result.push(line); continue;
  }
  if (inDbUps) {
    if (/^  - /.test(line)) { inDbUps = false; skipParams = false; }
    else {
      if (/^\s+type:\s+/.test(line) && !line.trim().startsWith('#')) {
        if (line.split('type:')[1].trim() !== 'org.cloudfoundry.existing-service') {
          result.push(line.replace(/(type:\s+).*/, '$1org.cloudfoundry.existing-service'));
          continue;
        }
      }
      if (/^\s+parameters:\s*$/.test(line)) skipParams = true;
      if (skipParams) {
        if (line.trim() === '') { skipParams = false; result.push(line); }
        else { result.push(line.trim().startsWith('#') ? line : `  # ${line.trimStart()}`); }
        continue;
      }
    }
  }
  result.push(line);
}

writeFileSync(mtaPath, result.join('\n'), 'utf8');
console.log('✓ mta.yaml updated');

// ── 2. Merge CDS config into package.json ─────────────────────────────────────

const pkgPath = join(ROOT, 'package.json');
const pkg = JSON.parse(readFileSync(pkgPath, 'utf8'));

const POOL = { max: 10, acquireTimeoutMillis: 5000 };
const HANA_KINDS = new Set(['hana', 'hana-cloud']);

const upsCdsConfig = {
  cds: {
    requires: {
      db: {
        kind: 'hana',
        pool: POOL,
      },
    },
  },
};

// If [production].db already targets a hana variant, also inject pool settings there.
const prodDb = pkg?.cds?.requires?.['[production]']?.db;
if (prodDb && HANA_KINDS.has(prodDb.kind)) {
  upsCdsConfig.cds.requires['[production]'] = { db: { pool: POOL } };
  console.log(`  → also merging pool into cds.requires.[production].db (kind: ${prodDb.kind})`);
}

function deepMerge(target, source) {
  for (const [key, val] of Object.entries(source)) {
    if (val && typeof val === 'object' && !Array.isArray(val) &&
        target[key] && typeof target[key] === 'object') {
      deepMerge(target[key], val);
    } else {
      target[key] = val;
    }
  }
  return target;
}

deepMerge(pkg, upsCdsConfig);
writeFileSync(pkgPath, JSON.stringify(pkg, null, 2) + '\n', 'utf8');
console.log('✓ package.json updated');

// ── helpers ───────────────────────────────────────────────────────────────────
function escRe(s) { return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'); }
