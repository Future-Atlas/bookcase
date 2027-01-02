# Production-only book metadata migration record

This is an archival copy of the SQL stored under production migration version
`20261113140844` (`repair_missing_post_metadata_provenance`). It is **not** a
migration to run. The repository's authoritative migration for this change is
`20261031180000_tag_book_metadata_provenance.sql`. Production and staging were
checked for the four columns, their defaults and both validated constraints
before the production history was reconciled. The production history statement
had MD5 `42617ae94161634b03fec37cc13c0ac3` when joined with a newline.

The historical SQL was:

```sql
-- Risk inventory: distinguish the provenance of catalog-derived labels from
-- user-owned reviews / ratings and from ISBN identifiers.
-- This is additive and does NOT delete or rewrite pre-existing book snapshots.
-- All legacy rows remain 'unverified' with no observed timestamp until a
-- separate, evidence-based migration plan is reviewed.
ALTER TABLE public.posts
    ADD COLUMN IF NOT EXISTS book_metadata_source TEXT NOT NULL DEFAULT 'unverified',
    ADD COLUMN IF NOT EXISTS book_metadata_observed_at TIMESTAMPTZ;
ALTER TABLE public.featured_books
    ADD COLUMN IF NOT EXISTS book_metadata_source TEXT NOT NULL DEFAULT 'unverified',
    ADD COLUMN IF NOT EXISTS book_metadata_observed_at TIMESTAMPTZ;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'posts_book_metadata_source_allowed'
      AND conrelid = 'public.posts'::regclass
  ) THEN
    ALTER TABLE public.posts ADD CONSTRAINT posts_book_metadata_source_allowed
      CHECK (book_metadata_source IN ('unverified','rakuten','ndl','editorial'));
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'featured_books_metadata_source_allowed'
      AND conrelid = 'public.featured_books'::regclass
  ) THEN
    ALTER TABLE public.featured_books
      ADD CONSTRAINT featured_books_metadata_source_allowed
      CHECK (book_metadata_source IN ('unverified','rakuten','ndl','editorial'));
  END IF;
END
$$;

COMMENT ON COLUMN public.posts.book_metadata_source IS
  'Origin of selected book labels at creation, not of the independent user review. Legacy rows are unverified.';
COMMENT ON COLUMN public.posts.book_metadata_observed_at IS
  'Client-observed capture time; informational only. It does not grant retention rights.';
COMMENT ON COLUMN public.featured_books.book_metadata_source IS
  'Original source of curated book labels. Covers and descriptions are no longer saved from API responses.';
COMMENT ON COLUMN public.featured_books.book_metadata_observed_at IS
  'Client-observed capture time; informational only. This is NOT a valid cache expiration guarantee.';
```

The one-time reconciliation workflow is designed to mark the repository version
as applied, remove only the production-only history record, and then apply only
`20261113013000_make_want_to_read_free.sql`. The unrelated session network
guard remains unapplied for a separate security review.
