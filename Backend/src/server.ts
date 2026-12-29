import { createApp } from "./app.js";

async function bootstrap(): Promise<void> {
  // Loaded first: nothing may start if the configuration is invalid.
  const { env } = await import("./config/env.js");

  const app = createApp();

  console.log(`${app.name} v${app.version}`);
  console.log(`Environment: ${env.NODE_ENV}, configured port: ${env.PORT}`);
  console.log("Application initialized successfully.");
}

bootstrap().catch((error: unknown) => {
  console.error(error instanceof Error ? error.message : "Startup failed");
  process.exitCode = 1;
});
