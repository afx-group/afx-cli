<!-- afx-rule-section {"slug":"env-data-migrations","title":"Environment, data and migrations","ids":["U-08","U-09","U-10","U-12"],"status":"guardrail","enforcer":"afx-remote-ops.sh, afx-policy-guard","applies":"all"} -->
### Environment, data and migrations
- Do not create or edit `.env` files or secrets. Env changes go through the owner (GitHub Secrets / Replit secrets), not code.
- Database migrations must be idempotent and non-destructive, are applied only when the code that uses them is on `main`, and are applied only through `scripts/afx-guard/afx-remote-ops.sh <venture> migrate-plan|migrate-apply`: dev database first, ledgered. Never run migrations against a database directly. Replit Agent: propose the migration in the PR, do not apply it.
- Super admins are only the three owner accounts, granted through environment config / the AllForX Hub. Never hard-code admin emails, roles, passwords or tokens.
- Do not invent data, prices, claims, metrics, contacts or release notes. Demo data must be clearly labelled as demo. A release claim needs live evidence.
<!-- block-short -->
### Environment, data, migrations. No `.env` or secrets in code (owner sets them). Migrations are idempotent, non-destructive, applied only through the sanctioned migration tooling (dev first, ledgered).
<!-- runtime:claude -->
Use `afx-remote-ops.sh <venture> migrate-plan|migrate-apply`.
<!-- runtime:replit -->
Never run migrations or touch production data: put the SQL file in your `replit/` branch; the lead applies it dev-first with `afx-remote-ops.sh <venture> migrate-plan|migrate-apply`.
<!-- runtime:all -->
Never hard-code admins. Never invent data, claims or metrics; demo data is labelled.
