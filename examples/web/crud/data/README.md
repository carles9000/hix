# CRUD Example — Data Fixtures

## Files

| File | Purpose |
|------|---------|
| `customers.dbf` / `customers.cdx` | Sample customer table (DBFCDX) used by the CRUD flow. Schema is defined in `examples/web/crud/www/models/customers.prg`. |
| `states.dbf` / `states.cdx` | Reference table for state codes used in the customers form. |

## Provenance

These are **synthetic fixtures** generated for the HIX CRUD example. They
contain fabricated names, addresses and state codes — **no real personal
data**. Feel free to wipe them and regenerate via the example's seed
script (`examples/web/crud/scripts/seed.prg` if present) or by entering
records through the UI.

## Rebuilding from scratch

The DBF/CDX files are versioned so that `cd examples/web/crud && app.exe`
works out of the box without an extra seeding step. Delete and recreate
them freely for your own testing — the schema is reconstructed by the
model on first write.

Harbour will regenerate the companion `.cdx` whenever the `.dbf` is
rewritten; keep them paired.
