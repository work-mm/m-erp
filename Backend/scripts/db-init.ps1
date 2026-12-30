# Run from the Backend folder. Creates the init migration once, then applies all migrations.
$ErrorActionPreference = "Stop"

function Invoke-Step($command) {
  & $command
  if ($LASTEXITCODE -ne 0) { throw "Step failed: $command" }
}

Invoke-Step { npm ci }
Invoke-Step { npm run build }
Invoke-Step { npx prisma validate }

$init = "prisma/migrations/20261230000000_init"
if (-not (Test-Path "$init/migration.sql")) {
  New-Item -ItemType Directory -Force $init | Out-Null
  Invoke-Step { npx prisma migrate diff --from-empty --to-schema-datamodel prisma/schema.prisma --script --output "$init/migration.sql" }
}

$secure = Read-Host "Password of martini_migration" -AsSecureString
$plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))

try {
  $env:NODE_ENV = "development"
  $env:MIGRATION_DATABASE_URL = "postgresql://martini_migration:" + [uri]::EscapeDataString($plain) + "@localhost:5432/martini_erp?schema=public"
  Invoke-Step { node scripts/migrate.mjs }
} finally {
  Remove-Item Env:MIGRATION_DATABASE_URL, Env:NODE_ENV -ErrorAction SilentlyContinue
  $plain = $null
}

Invoke-Step { npx prisma generate }
