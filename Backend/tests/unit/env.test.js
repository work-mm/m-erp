import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { loadMigrationEnv } from "../../dist/config/migration-env.js";

const server = fileURLToPath(new URL("../../dist/server.js", import.meta.url));

// An empty working directory, so the developer's real .env is never loaded.
const emptyDirectory = mkdtempSync(join(tmpdir(), "martini-env-"));

const SECRET = "fake-secret-123";
const url = (user, database, host = "localhost:5432") =>
  `postgresql://${user}:${SECRET}@${host}/${database}?schema=public`;

const valid = {
  NODE_ENV: "development",
  PORT: "5000",
  DATABASE_URL: url("martini_app", "martini_erp"),
};

function start(overrides) {
  const env = { ...process.env, ...valid, ...overrides };
  delete env.MIGRATION_DATABASE_URL;

  for (const [key, value] of Object.entries(env)) {
    if (value === undefined) delete env[key];
  }

  return spawnSync(process.execPath, [server], {
    cwd: emptyDirectory,
    env,
    encoding: "utf8",
  });
}

function assertRejected(overrides, field) {
  const result = start(overrides);
  const output = result.stdout + result.stderr;

  assert.equal(result.status, 1);
  assert.match(result.stderr, new RegExp(field));
  assert.doesNotMatch(output, new RegExp(SECRET));
  assert.doesNotMatch(output, /initialized/);
}

test("E01: valid settings start the application", () => {
  const result = start({});

  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /initialized successfully/);
});

test("E02: missing or out-of-range values stop startup", () => {
  assertRejected({ DATABASE_URL: undefined }, "DATABASE_URL");
  assertRejected({ NODE_ENV: undefined }, "NODE_ENV");

  for (const PORT of [undefined, "", "0", "65536", "50a", "-1"]) {
    assertRejected({ PORT }, "PORT");
  }
});

test("E03: the legacy database is rejected in every environment", () => {
  for (const NODE_ENV of ["development", "test", "production"]) {
    for (const name of ["martini", "MARTINI", "%6Dartini"]) {
      assertRejected({ NODE_ENV, DATABASE_URL: url("martini_app", name) }, "legacy");
    }
  }
});

test("unsafe database targets are rejected", () => {
  const targets = [
    "not-a-url",
    url("postgres", "martini_erp"),
    url("martini_migration", "martini_erp"),
    url("martini_app", "other_db"),
    url("martini_app", "martini_erp", "db.example.com:5432"),
    url("martini_app", "martini_erp", "localhost:6000"),
    `${url("martini_app", "martini_erp")}&host=db.example.com`,
    "postgresql://martini_app@localhost:5432/martini_erp",
  ];

  for (const DATABASE_URL of targets) {
    assertRejected({ DATABASE_URL }, "DATABASE_URL");
  }
});

test("E04: only the migration context needs the migration secret", () => {
  // The application starts without it (start() always removes it).
  assert.equal(start({}).status, 0);

  assert.throws(
    () => loadMigrationEnv({ NODE_ENV: "development" }),
    /MIGRATION_DATABASE_URL/,
  );

  const MIGRATION_DATABASE_URL = url("martini_migration", "martini_erp");
  const loaded = loadMigrationEnv({ NODE_ENV: "development", MIGRATION_DATABASE_URL });

  assert.equal(loaded.MIGRATION_DATABASE_URL, MIGRATION_DATABASE_URL);
});
