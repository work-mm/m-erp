import type { z } from "zod";

// Builds a message with field names and reasons only, never values.
export function envError(error: z.ZodError): Error {
  const details = [
    ...new Set(
      error.issues.map((issue) => {
        const field = issue.path.join(".");
        return issue.code === "custom" ? `${field} (${issue.message})` : field;
      }),
    ),
  ];

  return new Error(`Invalid environment configuration: ${details.join(", ")}`);
}
