// Applies migrations with the migration role. The secret lives only in this process.
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

import { loadMigrationEnv } from "../dist/config/migration-env.js";

let env;
try {
  env = loadMigrationEnv();
} catch (error) {
  console.error(error.message);
  process.exit(1);
}

const prisma = fileURLToPath(new URL("../node_modules/prisma/build/index.js", import.meta.url));

const result = spawnSync(process.execPath, [prisma, "migrate", "deploy"], {
  stdio: "inherit",
  env: { ...process.env, DATABASE_URL: env.MIGRATION_DATABASE_URL },
});

process.exit(result.status ?? 1);
