import assert from 'node:assert/strict';
import test from 'node:test';
import {
  assertMigrationDifference,
  fileVersions,
  migrationDifference,
} from '../../scripts/reconcile-production-want-to-read.mjs';

test('pins the approved migration files across Windows and Linux checkouts', () => {
  const versions = fileVersions('plan');
  assert.equal(versions.length, 81);
  assert.ok(versions.includes('20261113013000'));
});

test('identifies only the approved initial production drift', () => {
  const actual = migrationDifference(
    ['20260830130000', '20261031180000', '20261113013000', '20261203052139'],
    ['20260830130000', '20261113140844'],
  );
  assertMigrationDifference(actual, {
    localOnly: ['20261031180000', '20261113013000', '20261203052139'],
    remoteOnly: ['20261113140844'],
  });
});

test('refuses any extra pending migration', () => {
  const actual = migrationDifference(
    ['20261113013000', '20261203052139', '20261204100000'],
    [],
  );
  assert.throws(() => assertMigrationDifference(actual, {
    localOnly: ['20261113013000', '20261203052139'],
    remoteOnly: [],
  }), /Unexpected migration inventory/);
});

test('refuses an unrecognized remote migration', () => {
  const actual = migrationDifference(['20261113013000'], ['20261113140844', '20261201120000']);
  assert.throws(() => assertMigrationDifference(actual, {
    localOnly: ['20261113013000'],
    remoteOnly: ['20261113140844'],
  }), /Unexpected migration inventory/);
});
