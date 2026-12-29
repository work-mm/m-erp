import dotenv from "dotenv";
import { z } from "zod";

// Load environment variables
dotenv.config({
  quiet: true,
  override: false,
});

// Environment validation schema
export const envSchema = z.object({
  NODE_ENV: z.enum(["development", "test", "production"]),

  PORT: z
    .string()
    .regex(/^[0-9]+$/, "PORT must contain digits only")
    .transform(Number)
    .pipe(z.int().min(1).max(65535)),
});

// Environment type
export type Env = z.infer<typeof envSchema>;

// Validate environment variables
const result = envSchema.safeParse(process.env);

if (!result.success) {
  const invalidFields = [
    ...new Set(
      result.error.issues.map((issue) => issue.path.join("."))
    ),
  ];

  throw new Error(
    `Invalid environment configuration: ${invalidFields.join(", ")}`
  );
}

// Centralized application configuration
export const env: Readonly<Env> = Object.freeze(result.data);