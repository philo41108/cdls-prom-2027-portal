# Live baseline

`20261230000000_live_baseline.sql` is a snapshot of the production database's public
schema, generated from the live catalog: tables, columns, constraints, indexes,
policies, triggers and function bodies exactly as they are running today.

## What it is for

Rebuilding a **fresh, empty** Supabase project so it starts from the schema the
portal is actually running, instead of replaying a migration history that has
drifted away from production.

## Rules

- **This is the only file a fresh project should apply.** Run it once, against an
  empty database.
- **Do not replay anything in `supabase/migrations/` against a fresh project.** Those
  files are historical. Production moved past them; several were superseded, some
  define functions that have since been rewritten in place, and a few reference a
  schema state that no longer exists. They are kept for the record, not for
  bootstrap.
- **Never run this file against the existing production project.** Every object in
  it already exists there. It is a baseline, not a migration, and it is not written
  to be idempotent against a populated database.

## Before you rely on it

The file is a point-in-time snapshot. Anything applied to production after it was
generated is not in it. Regenerate it from the live catalog rather than editing it
by hand.
