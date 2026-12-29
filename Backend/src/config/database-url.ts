import { z } from "zod";

export type AppEnvironment = "development" | "test" | "production";

export type DatabaseRole = "martini_app" | "martini_migration";

const LOCAL_HOSTS = new Set(["localhost", "127.0.0.1", "[::1]"]);

const LEGACY_DATABASE = "martini";

const LOCAL_DATABASES = {
  development: "martini_erp",
  test: "martini_erp_test",
} as const;

// Returns the reason for rejecting the URL, never any part of its value.
// This only checks the text of the URL. It does not open a connection.
export function checkDatabaseUrl(
  value: string,
  environment: AppEnvironment,
  role: DatabaseRole,
): string | undefined {
  let url: URL;
  let database: string;
  let username: string;

  try {
    url = new URL(value);
    database = decodeURIComponent(url.pathname.slice(1));
    username = decodeURIComponent(url.username);
  } catch {
    return "not a valid URL";
  }

  if (url.protocol !== "postgresql:" && url.protocol !== "postgres:") {
    return "must be a PostgreSQL URL";
  }

  if (database.toLowerCase() === LEGACY_DATABASE) {
    return "the legacy database is forbidden";
  }

  if (!database || database.includes("/")) {
    return "database name is missing or invalid";
  }

  if (username !== role) {
    return `must connect as ${role}`;
  }

  if (!url.password) {
    return "password is missing";
  }

  // Parameters such as ?host= or ?dbname= could redirect the connection.
  for (const [key, parameter] of url.searchParams) {
    if (key !== "schema" || parameter !== "public") {
      return "only schema=public is allowed as a parameter";
    }
  }

  if (url.hash) {
    return "fragment is not allowed (encode # in the password as %23)";
  }

  if (environment !== "production") {
    if (!LOCAL_HOSTS.has(url.hostname) || (url.port || "5432") !== "5432") {
      return "must point to the local server on port 5432";
    }

    if (database !== LOCAL_DATABASES[environment]) {
      return `database must be ${LOCAL_DATABASES[environment]}`;
    }
  }

  return undefined;
}

export function databaseUrlSchema(
  environment: AppEnvironment,
  role: DatabaseRole,
) {
  return z.string().superRefine((value, context) => {
    const reason = checkDatabaseUrl(value, environment, role);

    if (reason) {
      context.addIssue({ code: "custom", message: reason });
    }
  });
}
