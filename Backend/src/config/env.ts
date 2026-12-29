import dotenv from "dotenv";
import { z } from "zod";

import { databaseUrlSchema } from "./database-url.js";
import { envError } from "./env-error.js";

// Load environment variables
dotenv.config({
  quiet: true,
  override: false,
});

const nodeEnvSchema = z.enum(["development", "test", "production"]);

// The database rules depend on the environment. An invalid NODE_ENV
// falls back to the development rules and is still reported below.
const environment = nodeEnvSchema.safeParse(process.env.NODE_ENV).data ?? "development";

// Environment validation schema
const envSchema = z.object({
  NODE_ENV: nodeEnvSchema,

  PORT: z
    .string()
    .regex(/^[0-9]+$/, "PORT must contain digits only")
    .transform(Number)
    .pipe(z.int().min(1).max(65535)),

  DATABASE_URL: databaseUrlSchema(environment, "martini_app"),
});

// Environment type
export type Env = z.infer<typeof envSchema>;

// Validate environment variables
const result = envSchema.safeParse(process.env);

if (!result.success) {
  throw envError(result.error);
}

// Centralized application configuration
export const env: Readonly<Env> = Object.freeze(result.data);
