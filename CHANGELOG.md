# Changelog

## 0.2.0 (2026-12-18)

Initial release.

- `create/4`, `verify/1`, `get/2`, `list/0`
- Lifecycle: `suspend/2`, `unsuspend/2`, `retire/3`, `regenerate/2`, `update/3`
- Audit trail via `list_events/1`
- Cross-instance `export_key/2` and `import_key/3`
- Persistence on PostgreSQL or SQLite
