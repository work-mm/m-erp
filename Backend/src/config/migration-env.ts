import { z } from "zod";

import { databaseUrlSchema, type AppEnvironment } from "./database-url.js";
import { envError } from "./env-error.js";

// For the migration runner only. The application must never import this file.
// It does not load .env: the migration secret is injected into its own process.
export function loadMigrationEnv(
  source: NodeJS.ProcessEnv = process.env,
): Readonly<{ NODE_ENV: AppEnvironment; MIGRATION_DATABASE_URL: string }> {
  const nodeEnvSchema = z.enum(["development", "test", "production"]);
  const environment = nodeEnvSchema.safeParse(source.NODE_ENV).data ?? "development";

  const result = z
    .object({
      NODE_ENV: nodeEnvSchema,
      MIGRATION_DATABASE_URL: databaseUrlSchema(environment, "martini_migration"),
    })
    .safeParse(source);

  if (!result.success) {
    throw envError(result.error);
  }

  return Object.freeze(result.data);
}
