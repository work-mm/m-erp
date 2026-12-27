import { createApp } from "./app.js";

function bootstrap(): void {
  const app = createApp();

  console.log(`${app.name} v${app.version}`);
  console.log("Application initialized successfully.");
}

bootstrap();