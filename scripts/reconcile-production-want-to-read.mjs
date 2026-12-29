import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFileSync, readdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const migrationsDir = join(root, 'supabase', 'migrations');
const productionRef = 'jeyxadmkbzgpkveomesz';
const provenanceVersion = '20261031180000';
const freeVersion = '20261113013000';
const historicVersion = '20261113140844';
const sessionGuardVersion = '20261203052139';
const expectedFiles = new Map([
  ['20261031180000_tag_book_metadata_provenance.sql', '86757fb2edfc56eab8d00eb4b7fa07bccb5c3f0441b4f76d92584391cfc6e185'],
  ['20261113013000_make_want_to_read_free.sql', '290a0397f7cb0acbce8f882a4f2d1b3a6ef2dc28f91a59fd365705a20d2fac35'],
  ['20261203052139_session_network_guard.sql', 'f3f0c4d4c3b5ee93b5f8b2970cb2f19588dc8126c8505844e84656f984f961e0'],
]);

export function migrationDifference(localVersions, remoteVersions) {
  const local = new Set(localVersions);
  const remote = new Set(remoteVersions);
  return {
    localOnly: [...local].filter((version) => !remote.has(version)).sort(),
    remoteOnly: [...remote].filter((version) => !local.has(version)).sort(),
  };
}

export function assertMigrationDifference(actual, expected) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(`Unexpected migration inventory: ${JSON.stringify(actual)}`);
  }
}

function dbEnvironment() {
  const ref = process.env.SUPABASE_PROJECT_ID;
  if (ref !== productionRef || process.env.CONFIRM_PROJECT_ID !== productionRef) {
    throw new Error('Production project confirmation does not match the approved target');
  }
  let url;
  try {
    url = new URL(process.env.SUPABASE_DB_URL || '');
  } catch {
    throw new Error('Production database URL is missing or malformed');
  }
  if (!['postgres:', 'postgresql:'].includes(url.protocol) ||
      url.username !== `postgres.${productionRef}` || url.pathname !== '/postgres' ||
      url.port !== '5432' ||
      (url.hostname !== 'pooler.supabase.com' && !url.hostname.endsWith('.pooler.supabase.com'))) {
    throw new Error('Database URL does not point to the approved production Session pooler');
  }
  return {
    ...process.env,
    PGHOST: url.hostname,
    PGPORT: url.port,
    PGUSER: decodeURIComponent(url.username),
    PGPASSWORD: decodeURIComponent(url.password),
    PGDATABASE: 'postgres',
    PGSSLMODE: 'require',
  };
}

function sql(query, env) {
  const result = spawnSync('psql', ['-X', '-A', '-t', '-v', 'ON_ERROR_STOP=1', '-c', query], {
    cwd: root,
    env,
    encoding: 'utf8',
    timeout: 30000,
  });
  if (result.error || result.status !== 0) {
    throw new Error('Read-only production database check failed');
  }
  return result.stdout.trim();
}

export function fileVersions(phase) {
  const files = readdirSync(migrationsDir).filter((name) => /^\d{14}_[^/]+\.sql$/.test(name));
  const versions = files.map((name) => name.slice(0, 14));
  const expectedCount = phase === 'before-push' ? 80 : 81;
  if (versions.length !== expectedCount || new Set(versions).size !== versions.length) {
    throw new Error('Repository migration inventory changed; stop this one-time workflow');
  }
  for (const [name, expected] of expectedFiles) {
    if (phase === 'before-push' && name.startsWith(sessionGuardVersion)) continue;
    const contents = readFileSync(join(migrationsDir, name), 'utf8').replace(/\r\n/g, '\n');
    const hash = createHash('sha256').update(contents).digest('hex');
    if (hash !== expected) throw new Error(`Approved migration file changed: ${name}`);
  }
  return versions;
}

function verifyMetadataState(env) {
  const result = sql(`SELECT
    (SELECT count(*) = 4 FROM information_schema.columns
      WHERE table_schema='public' AND table_name IN ('posts','featured_books')
        AND column_name IN ('book_metadata_source','book_metadata_observed_at'))
    AND (SELECT count(*) = 2 FROM pg_constraint
      WHERE conname IN ('posts_book_metadata_source_allowed','featured_books_metadata_source_allowed')
        AND convalidated)
    AND to_regclass('session_security.settings') IS NULL`, env);
  if (result !== 't') throw new Error('Production schema does not match the approved pre-migration state');
}

function verifyWantToReadState(env, shouldBeFree) {
  const definition = sql(`SELECT pg_get_functiondef('public.current_user_can_use_want_to_read()'::regprocedure)`, env);
  const exposure = sql(`SELECT pg_get_functiondef('public.profile_can_expose_want_to_read(uuid)'::regprocedure)`, env);
  const policies = sql(`SELECT string_agg(policyname, ',' ORDER BY policyname) FROM pg_policies
    WHERE schemaname='public' AND tablename='want_to_read_books' AND cmd='SELECT'`, env);
  if (shouldBeFree) {
    if (!definition.includes('public.is_profile_active(auth.uid())') ||
        !exposure.includes('public.can_view_profile_content(target_profile_id)') ||
        exposure.includes("'premium'") || policies !== 'Visible want-to-read shelves can be read') {
      throw new Error('Free want-to-read permissions did not reach the expected state');
    }
  } else if (!definition.includes("'premium'") || !exposure.includes("'premium'") ||
             policies !== 'Active subscriber want-to-read shelves can be read') {
    throw new Error('Want-to-read is not in the expected pre-migration state');
  }
}

function main() {
  const phase = process.argv[2];
  if (!['plan', 'before-push', 'after-push'].includes(phase)) {
    throw new Error('Expected a named reconciliation phase');
  }
  const env = dbEnvironment();
  const local = fileVersions(phase);
  const remote = sql('SELECT version FROM supabase_migrations.schema_migrations ORDER BY version', env)
    .split(/\r?\n/).filter(Boolean);
  const expectedByPhase = {
    'before-push': { localOnly: [freeVersion], remoteOnly: [] },
    'after-push': { localOnly: [sessionGuardVersion], remoteOnly: [] },
  };
  const difference = migrationDifference(local, remote);
  let state;
  if (phase === 'plan') {
    const states = {
      original: { localOnly: [provenanceVersion, freeVersion, sessionGuardVersion], remoteOnly: [historicVersion] },
      'provenance-added': { localOnly: [freeVersion, sessionGuardVersion], remoteOnly: [historicVersion] },
      repaired: { localOnly: [freeVersion, sessionGuardVersion], remoteOnly: [] },
      completed: { localOnly: [sessionGuardVersion], remoteOnly: [] },
    };
    state = Object.keys(states).find((key) => JSON.stringify(states[key]) === JSON.stringify(difference));
    if (!state) throw new Error(`Unexpected migration inventory: ${JSON.stringify(difference)}`);
  } else {
    assertMigrationDifference(difference, expectedByPhase[phase]);
  }
  verifyMetadataState(env);
  if (state === 'original' || state === 'provenance-added') {
    const historicHash = sql(`SELECT md5(array_to_string(statements,E'\\n'))
      FROM supabase_migrations.schema_migrations WHERE version='${historicVersion}'`, env);
    if (historicHash !== '42617ae94161634b03fec37cc13c0ac3') {
      throw new Error('Historical production migration differs from the audited record');
    }
  }
  verifyWantToReadState(env, phase === 'after-push' || state === 'completed');
  process.stdout.write(phase === 'plan' ? `${state}\n` : `Verified production reconciliation phase: ${phase}\n`);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) main();
