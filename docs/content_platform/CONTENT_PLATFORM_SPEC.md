# Content Platform Spec (Stages 14–21)

Date: **2026-07-29**
Branch: `feature/content-platform` (base `origin/refactor/chat-tab`)
Worktree: `/Users/annasuvorova/student_platform_content`
Remote Supabase (read-only confirmed): `gwdanmwluhrcfxbnplwd`
Codex thread: `019fa373-81f2-7962-a8c9-81d86cb62311`

Implementation contract. Does **not** replace `docs/master_roadmap.md`.
Acceptance: `ACCEPTANCE_CHECKLIST.md`. Active work: `docs/agent_coordination/CURRENT_TASK.md`.

---

## 0. Session constraints

Owner-authorized Stage 14–19 migrations and `content-media`, `subject-media`,
`vacancy-media` deploys are completed. From this point, no **further** remote
migration apply, Edge deploy or GitHub push (including force) without an
explicit owner command; no real-data import; no `service_role` in Flutter Web;
no deletion of existing production data; no edits to already-applied
migrations; no duplicate roadmap.

Owner-authorized Stage 19.1 foundation apply completed on `2026-08-25`
(`20260825102603_academic_ingestion_identity_foundation`,
`20260825102845_academic_process_calendar_foundation`). No curriculum/calendar
data was imported; both server dry-runs remain explicitly apply-disabled.

Local commits after Codex **APPROVE** are allowed.

---

## 1. Remote summary (audit baseline + current state)

### Remote DB (`gwdanmwluhrcfxbnplwd`)

| Area | Live |
|---|---|
| News | `news_posts`, `news_versions`, `news_views`, `news_media_cleanup_queue`; audience enum **`all`\|`group`** only |
| Reviews 13.6 | `entity_reviews`, `review_tags`, `review_reports`, `review_moderation_actions`, `app_feature_flags` |
| Subject profiles / imports | `subject_student_profiles`, `subject_import_*`, `teacher_import_*` |
| Content Platform Stages 14–19 | Applied: `content_items*`, vacancies, points ledger, reference tables, placements/templates and Import Studio |

### Live RBAC permission codes (confirmed)

`content.read`, `content.write`, `content.publish`, `moderation.read`, `moderation.write`, `moderation.action`, `academic.read`, `subjects.write`, `teachers.write`, `students.read`, `students.write`, `students.suspend`, `groups.write`, `terms.manage`, `dashboard.view`, `audit.read`, `roles.manage`.

### App surfaces

| Surface | State |
|---|---|
| News | Production; shared renderer in `packages/student_ui` |
| Home «Застрял с заданием?» | Hardcoded `_HelpCard` |
| Profile «Лента» | Hardcoded `_demoFeed` |
| Reference / vacancies | Hardcoded `_helpItems` / `_demoJobs` |
| Reviews mobile | Backend exists; authoring UI largely missing |
| Points | None |
| Import | CLI + admin XLSX for teachers/subjects/students |

### Reuse decisions

1. Do **not** overload `news_posts` for promo / reference / vacancies / profile feed.
2. Reuse news security patterns (DEFINER RPCs, FORCE RLS, revoke client DML, versions, private signed media).
3. Extend news audience via junctions + locked legacy semantics (Stage 15.2).
4. Extend `entity_reviews` for moderation + points; no second reviews system.
5. Vacancies = dedicated domain model.
6. Subject content extends existing profile tables + private assets; IDs only.
7. Import Studio wraps existing academic import paths; no Web `service_role`.

---

## 2. Stage 14 — Managed Content foundation (locked DDL contract)

### 2.1 Concepts

content item · approved template · placement · audience · asset · version · origin (`demo|admin|import|user_submission`) · allowlisted events.

### 2.2 Stage 14 permission scope

Stage 14 RPCs use **only** live keys: `content.read` / `content.write` / `content.publish` via `private.require_admin_permission(...)`.
No new permission codes in Stage 14.

### 2.3 Tables

```
content_templates
  key text not null
  schema_version int not null
  title text not null
  allowed_placements text[] not null
  schema_doc jsonb not null default '{}'::jsonb   -- Admin docs only; NOT runtime engine
  is_active boolean not null default true
  primary key (key, schema_version)
  -- Immutability enforcement (required):
  -- Once (key, schema_version) is referenced by any content_items OR content_item_versions
  -- snapshot, UPDATE/DELETE of schema_doc / allowed_placements / validator semantics is forbidden.
  -- Evolution = INSERT a new schema_version. Enforced by trigger + SQL security assertion.

content_items
  id uuid PK default gen_random_uuid()
  template_key text not null
  schema_version int not null
  -- FK (template_key, schema_version) → content_templates
  status text not null check (status in ('draft','published','archived'))
  origin text not null check (origin in ('demo','admin','import','user_submission'))
  title text not null default ''
  payload jsonb not null default '{}'::jsonb
  priority int not null default 0
  starts_at timestamptz null
  ends_at timestamptz null
  is_hidden boolean not null default false
  audience_mode text not null
    check (audience_mode in ('all','groups','users','groups_and_users'))
  version_number int not null default 1
  row_version int not null default 1              -- optimistic concurrency
  created_by / updated_by / published_by uuid null
  published_at timestamptz null
  created_at / updated_at timestamptz not null default now()
  check (ends_at is null or starts_at is null or ends_at > starts_at)
  -- NO sort_order on content_items (ordering lives on placements only)

content_item_versions
  id uuid PK
  content_item_id uuid not null references content_items(id) on delete cascade
  version_number int not null
  snapshot jsonb not null
  created_by uuid null
  created_at timestamptz not null default now()
  unique (content_item_id, version_number)

content_item_placements
  content_item_id uuid not null references content_items(id) on delete cascade
  placement text not null check (placement in ('home_promo','profile_feed','reference'))
  sort_order int not null default 0              -- SOLE order source per placement
  primary key (content_item_id, placement)

content_item_audience_groups
  content_item_id uuid not null references content_items(id) on delete cascade
  group_id uuid not null references groups(id) on delete cascade
  primary key (content_item_id, group_id)

content_item_audience_users
  content_item_id uuid not null references content_items(id) on delete cascade
  user_id uuid not null references users(id) on delete cascade
  primary key (content_item_id, user_id)

content_assets
  id uuid PK
  content_item_id uuid not null references content_items(id) on delete cascade
  storage_bucket text not null
  storage_path text not null
  mime_type text not null
  byte_size bigint not null check (byte_size >= 0)
  checksum text null
  created_by uuid null
  created_at timestamptz not null default now()
  unique (storage_bucket, storage_path)
  -- Stage 14: FK to content_items only (no polymorphic owner_kind).
  -- Later domains (vacancy/subject) get their own asset tables or Stage-gated extension.

content_media_cleanup_queue
  id uuid PK
  storage_bucket text not null
  storage_path text not null
  source_content_item_id uuid null
  source_title text null
  enqueued_at timestamptz not null default now()
  attempts int not null default 0
  last_error text null
  processed_at timestamptz null

content_item_dismissals
  content_item_id uuid not null references content_items(id) on delete cascade
  user_id uuid not null references users(id) on delete cascade
  dismissed_at timestamptz not null default now()
  can_reshow_after timestamptz null
  primary key (content_item_id, user_id)

content_item_events
  id uuid PK
  content_item_id uuid not null references content_items(id) on delete cascade
  user_id uuid not null references users(id) on delete cascade
  event_type text not null check (event_type in ('impression','click'))
  event_hour timestamptz not null   -- UTC hour bucket set by RPC only
  created_at timestamptz not null default now()
  unique (content_item_id, user_id, event_type, event_hour)
  -- record_content_event computes event_hour in UTC; direct client DML forbidden

content_audit_log
  id uuid PK
  actor_user_id uuid null
  action text not null
  entity_type text not null
  entity_id uuid null
  meta jsonb not null default '{}'::jsonb   -- ids/status only; no PII dumps
  created_at timestamptz not null default now()
```

Every table: `ENABLE` + `FORCE` RLS; `REVOKE ALL` from PUBLIC/anon/authenticated; table DML only `service_role`; client via RPCs.

### 2.4 Ordering

Mobile/admin lists for a placement sort by:

1. `content_item_placements.sort_order` ASC
2. `content_items.priority` DESC
3. `published_at` DESC NULLS LAST

`admin_reorder_content_placement(
  p_placement text,
  p_ordered_ids uuid[],
  p_expected_row_versions int[]
)` requires equal-length arrays, rejects duplicate IDs, locks affected
`content_items` in deterministic UUID order, validates every expected
`row_version`, updates only placement `sort_order`, and increments
`content_items.row_version` for every affected item. Any mismatch rolls back
the whole reorder.

Sort order is stored only on placement rows; item `row_version` changes only as a concurrency token.

### 2.5 Audience mode consistency

| mode | Junction invariant | Match |
|---|---|---|
| `all` | both junctions empty | every eligible authenticated student |
| `groups` | ≥1 group; users empty | active enrollment in any listed group |
| `users` | ≥1 user; groups empty | explicit user row |
| `groups_and_users` | ≥1 group and ≥1 user | OR of group membership and explicit user |

Publish rejects empty targeted audience (resolved count = 0).
Setter is transactional: replace junctions + set mode + bump `row_version`.
Single helper `private.content_item_visible_to_user(item_id, user_id)` shared by mobile list and admin preview count.

### 2.6 Optimistic concurrency

Mutating admin RPCs that touch an existing item take `p_expected_row_version int` (single-item) or `p_expected_row_versions int[]` (reorder). Mismatch → conflict error and full rollback. Success increments `row_version`.
Applies to: update draft, set placements, set audience, publish, unpublish, archive, restore version, reorder.
Exception: `admin_create_content_draft` has no prior row_version.

### 2.7 Payload validation (fail-closed; no pg_jsonschema)

Remote has **no** `pg_jsonschema`. Runtime validator:

`private.validate_content_payload(template_key, schema_version, payload) returns void`

Implemented as **versioned PL/pgSQL** per-template field checks (required keys, types, max lengths, enums, CTA allowlist).
This is **not** a JSON Schema engine. `schema_doc` is UI documentation only — never executed as a schema engine.
Unknown template / inactive / wrong schema_version / extra unknown keys → exception.
Publish re-validates.

**Asset-in-payload invariant (publish + restore):** every `*_asset_id` / asset ref inside payload/blocks must:

1. exist in `content_assets`;
2. belong to the **same** `content_item_id`;
3. pass the template MIME/type rule for that field.

Missing/foreign/wrong-MIME asset → loud failure (no silent drop).

Admin Home Promo and Profile Feed image uploads identify PNG/JPEG/WebP by
their file headers; unknown formats fail before upload. Custom promo icons
accept only PNG/WebP. This does not rewrite already published assets.

Local image-delivery work (not yet deployed): the Admin picker attempts
bounded lossless recompression only for simple static 8-bit PNG images without
metadata, up to 4 megapixels (1 megapixel and 2 MiB input on Web to bound
main-isolate work). Input and output must decode to the same size
and every RGBA pixel must match; the result must also be smaller. JPEG up to
5 MiB (apart from the reviewed automatic photo path below), WebP, animated images, images with metadata and uncertain inputs remain
unchanged. To preserve existing Admin Web behaviour, an oversized JPEG may
still use the legacy lossy worker, subject to its EXIF/color checks. That
worker cannot guarantee QR or fine-text preservation and its Web runtime has
not been revalidated here. There is no automated distinction between photos
and QR/diagrams, so general safe JPEG optimisation remains open. This does
not store a second server-side original. The source
file on the administrator's device is not changed. The picker accepts up to
20 MiB of source input but still enforces the 5 MiB upload ceiling after
optimization. VM tests pass; the Chrome test did not complete, so Web
compatibility and responsiveness remain unverified. News, Home Promo and Profile Feed
retain their existing upload, versioning and access-control contracts. Custom
icons are excluded. Existing published assets require a separately reviewed
retention and conditional-swap process; local conversion alone is not a
production migration or proof that originals can be restored from Storage.

Local QA change: News, Home Promo and Profile Feed attempt compression after
file selection. The existing lossy JPEG worker is used for eligible JPEGs
above 512 KiB after conservative format checks. Before editor mutation, a
review dialog presents both images, sizes and an original-byte option. The
dialog warns that compression removes EXIF (including location) and detail;
the local source is unchanged. Original files above 5 MiB cannot be uploaded.
The accepted EXIF subset is limited to allowlisted standard image, Exif, GPS
and interoperability tags with bounded value offsets and orientation 1;
SubIFDs, maker notes and unknown tags fall back unchanged.
Unsupported images fall back to original bytes or, above the upload limit, a
clear error. On Web, eligible still PNG/WebP may produce a reviewed WebP copy
with alpha validated against the resized source. Metadata, animation, unusual
formats and oversized inputs fall back. JPEG and these copies aim for 512 KiB,
but keep a larger candidate if the configured colour-error limit rules out
smaller candidates; the actual size and missed target are shown. Resizing can
change transparent edges and text: alpha validation and the mean-colour metric
do not prove QR or text readability. QR/document protection depends on choosing
original; the client cannot prove that a photo contains no QR or fine text.
This local change is not deployed; native platforms without the Web workers
retain the original.

Local Home Promo icon follow-up: custom PNG/WebP icons up to 5 MiB now use
the same guarded preparation before editor mutation. Lossy conversions offer
an original-versus-optimized choice; valid animated images or optimization
failures retain the original, while unsupported formats are rejected. This
does not change existing published assets or grant upload permissions. The
actual browser file-selection and production upload paths remain unverified.

CTA rules v1:

- internal route from fixed allowlist (e.g. `/diary`, `/info`, `/chat/...` patterns approved in migration); **or**
- `https:` URL (host allowlist starts empty / product-approved list in migration constants).

### 2.8 Templates v1

| key | schema_version | allowed_placements | Payload (validated) |
|---|---|---|---|
| `home_promo_v1` | 1 | `{home_promo}` | title, subtitle, icon_key, gradient_colors[2..4], image_asset_id?, cta_label, cta_route?, cta_url?, dismissible, reshow_after_hours? |
| `profile_feed_card_v1` | 1 | `{profile_feed}` | title, subtitle, image_asset_id?, cta_label, cta_route?, cta_url? |
| `reference_article_v1` | 1 | `{reference}` | **Legacy/compat:** requires `category` (string), `icon_key`, `short_text`, blocks[] (`text\|image\|file\|link\|cta`), optional `cta`. Category string is **not** identity SoT once categories table exists. |
| `reference_article_v1` | 2 | `{reference}` | **Canonical for new Admin writes:** `icon_key`, `short_text`, blocks[] (`text\|image\|file\|link\|cta`), optional top-level `cta`. **No** client-controlled `category` field — category SoT is `reference_categories` FK. Server may denormalize category title into read models only. |

Placement must be ∈ `allowed_placements`.

### 2.9 Version snapshot + restore

Snapshot JSON includes: payload, template_key, schema_version, schedule, priority, is_hidden, audience_mode, placements[], audience_group_ids[], audience_user_ids[], asset_ids[].
Restore creates a **new** `version_number`, writes draft fields from snapshot, bumps `row_version`; does **not** auto-publish. Missing referenced asset → loud failure.

### 2.10 Events / privacy

- Allowlist: `impression`, `click` only.
- Dedupe: unique `(user, item, event_type, event_hour)` where `event_hour` is a UTC hour bucket written by RPC (not `date_trunc` expression index on timestamptz).
- Caller must currently be allowed to see the item.
- Retention target: raw 30 days then purge (function prepared; cron later).
- No device fingerprint / location / free-text / CTA URL stored in events.

### 2.11 Safe delete (chosen rule)

Two different operations — do not mix:

1. **Individual asset deletion** is forbidden while the current item (any status) still references that asset in payload/blocks or `content_assets` row for the item. Detach via a new draft version first if needed.
2. **`admin_safe_delete_content`** (`content.publish`) may delete an **archived** item, its version history and assets **transactionally** after queueing storage cleanup:
   1. status must be `archived`;
   2. enqueue all asset paths into `content_media_cleanup_queue`;
   3. delete item (cascades versions/placements/audience/assets/events/dismissals);
   4. write audit log.

Edge drain of the cleanup queue was subsequently deployed as part of the
owner-authorized Stage 14–19 rollout.

### 2.12 RPCs

Admin: `admin_list_content_items`, `admin_get_content_item`, `admin_create_content_draft`, `admin_update_content_draft`, `admin_set_content_placements`, `admin_set_content_audience`, `admin_preview_content_audience`, `admin_publish_content`, `admin_unpublish_content`, `admin_archive_content`, `admin_list_content_versions`, `admin_restore_content_version`, `admin_reorder_content_placement`, `admin_safe_delete_content`.

Mobile: `get_my_content_for_placement`, `dismiss_content_item`, `record_content_event`.

### 2.13 Storage

Private bucket `content-media`; Edge `content-media` deployed; signed
upload/download; MIME/size whitelist; path `content/{actor}/{uuid}.ext`.
Every signed URL re-checks authorization.

### 2.14 Demo governance (14.1)

- `origin=demo`; Admin filter «Демо»; archive/delete via Admin.
- Successful server empty/delete ⇒ no hardcoded resurrection for that slot.
- Server error ⇒ error/last-good-cache; never silent demo-as-live.
- Keep current hardcoded UI until migration/replacement ready; dual-read must label demos.

---

## 3. Stage 15 — Home / News / Profile

### 15.1 Home promo

Managed `home_promo` + `home_promo_v1`; shared `StudentHomePromoCard` in `packages/student_ui`; Admin preview = same widget; cache-first + resume/pull-to-refresh; dismiss via `content_item_dismissals`.

### 15.2 News audience (locked semantics)

Add `news_audience_groups`, `news_audience_users` (composite PKs, lookup indexes, FORCE RLS, no client DML). Do **not** rewrite the news backend.

**Legacy column projection** (enum stays `all|group` for compatibility):

- Junctions empty → existing legacy semantics (`all` / single `group` + `audience_group_id`).
- Any junction exists → `audience_type` projected as `'group'` (never `'all'` with junctions).
- Groups / mixed → `audience_group_id` = first deduplicated group id (old clients).
- Users-only → `audience_group_id = NULL` with `audience_type='group'` (legacy readers see no single-group match; new resolver uses junctions).
- Cross-table invariants via deferred constraint triggers (CHECK cannot inspect junctions).

**Shared resolver** `private.news_audience_matches_user(post_id, user_id)` used by:

- `get_my_published_news`
- `mark_news_seen`
- admin recipient preview (counts only, no PII list)
- any visibility gate used before signed media for news

Match rules:

1. `audience_type='all'` **and** both junctions empty → all **eligible** students.
2. `audience_type='group'` + `audience_group_id` set **and** junctions empty → that group (legacy).
3. If **any** junction row exists → junctions are the **sole** match source (legacy columns ignored for matching). Match = group membership OR explicit user.
4. Eligibility uniform everywhere: active user + active non-ended enrollment. Blocked / transferred / unknown / unenrolled never match.

The student opens the news reader by tapping a card on the home carousel.
The reader opens the selected publication UUID and lets the student swipe
through the rest of the authorized feed. The home screen refreshes the feed
through `get_my_published_news()`.

The reader shows publication text immediately. It revalidates each cover
against the local media cache and can fetch a missing cover during a verified
online session. Going offline or changing accounts cancels the session check
for pending covers. Without a usable cover, the reader shows the publication
title and text using the same card design.

**Transactional `admin_set_news_audience`** (`content.write`, draft-only, locks row + `expected_version`):

- `all` → clear junctions; `audience_type='all'`; `audience_group_id=null`
- `groups` → ≥1 group; clear users; project first group + full group junctions; `audience_type='group'`
- `users` / `groups_and_users` → non-empty junctions; never leave `audience_type='all'` with junctions
- Audit meta: mode + counts only (not user-id arrays)

**Lifecycle coverage** (not only the setter):

- `admin_update_news_draft` rejects direct audience-field patches (use setter only).
- Snapshots include normalized audience ids/mode; restore + duplicate copy junctions transactionally.
- Publish rejects invalid/empty targeted audiences.
- Published posts: unpublish → edit audience → publish.

**Client dual-read (fail-closed writes):**

- Missing new RPCs: legacy all/single-group editing remains; multi-group/user controls disabled with explicit compatibility state; never silent collapse into legacy fields.
- Cache/image bytes user-scoped; evict/replace on logout, account switch, audience revocation, archive/unpublish, successful refresh. Test A→B same device + revoked-audience stale cache.

Hidden/archived/unpublished never leak via RPC/cache/signed URL.

### 15.3 Profile feed

Placement `profile_feed` only by explicit admin choice; **no auto-copy from news**.

Locked contracts (Codex plan):

- Feed is a **list**: parse/cache all valid `profile_feed_card_v1` rows in server order; one malformed row must not hide siblings; no per-card N+1.
- The mobile cache binds placement metadata to the account and project. Cached images require a valid signed download grant, including in the admitted offline workspace. Legacy metadata is revalidated online before use.
- Mobile keeps a ready, authorized card during a background refresh. An empty or denied placement response clears it. A missing RPC or transport failure leaves only still-authorized saved cards. While Home is open, the signed-in Profile tab starts preparing the authorized feed in the background. An already open Profile displays a new card as soon as its image is decoded.
- Managed `impression` once per visible card + `click` before CTA; never for demo.
- Admin create/list require `template_key=profile_feed_card_v1` **and** placement `profile_feed` via explicit action only.
- `image_asset_id` edit disabled until signed asset path; preserve existing ids; no raw paths / broken images.
- No new SQL if Stage 14 seed already present.

---

## 4. Stage 16 — Subjects & reference

### 16.1 Subject card editor

Text/links/ordering foundation for the student-facing subject card. Binary images/files upload stays in **16.2** (no editable `image_asset_id` in 16.1; §Q image/file checkboxes stay open).

#### Locked contracts (Codex plan)

**Field ownership**

| Aggregate | Owns |
|---|---|
| `subject_catalog` | name, full description, department, control form, requirements, learning outcomes, useful links, status |
| `subject_student_profiles` | short description, what to expect, how to pass / prep tips, useful materials note, common pitfalls, relevance date, section order |
| `subject_offering_student_profiles` | offering-specific notes only (`local_description`, `teacher_specific_note`, `assessment_note`, `workload_note`, `semester_tips`) |
| `curriculum_subjects` (via offering) | `hours_total`, `credits` — **SoT**; never duplicated onto `subject_student_profiles` |
| `offering_teachers` | teacher links by `(subject_offering_id, teacher_id)` only |

**Merge (offering → effective card):** blank override strings normalize to `NULL`. `NULL` inherits catalog/profile. Same mapping in SQL `get_subject_card`, Dart model, Admin Preview, and Mobile renderer.

| Offering field | Merge rule |
|---|---|
| `local_description` | Overrides effective `description` |
| `semester_tips` | Overrides effective `how_to_pass` |
| `teacher_specific_note` | Additive offering-only section (not an override) |
| `assessment_note` | Additive offering-only section |
| `workload_note` | Additive offering-only section |

Lookups/writes use `subject_id` / `subject_catalog_id` / `subject_offering_id` — **name is never a key**.

**Hours/credits:** resolved only through selected `subject_offering_id` → curriculum. Without offering → show unavailable; no invented catalog defaults. Editing hours/credits is a separate ID-bound curriculum operation, not the catalog profile setter.

**Teachers:** editable only when an offering is explicitly selected; persist only via transactional RPC writing `offering_teachers`. No offering → picker disabled/read-only; never persist teacher names or synthesize catalog-level teacher links.

**Section order:** fixed allowlist of keys (shared Dart + SQL). Reject unknown keys and duplicates. Omitted supported keys append in default order.

Default allowlist (order):
`short_description`, `description`, `learning_outcomes`, `what_to_expect`, `how_to_pass`, `requirements`, `useful_materials_note`, `useful_links`, `common_pitfalls`, `teachers`, `hours_credits`, `relevance_date`, `teacher_specific_note`, `assessment_note`, `workload_note`.

Additive offering-only keys appear only when the offering has a non-null value; if omitted from a stored order they append after `relevance_date` in the default relative order above.

**Concurrency / versions / audit**

- Every edited aggregate requires optimistic concurrency (`row_version` / expected version).
- Catalog+profile update locks rows, updates atomically, increments version, writes one complete `subject_versions` snapshot including all 16.1 fields; restore is transactional and includes new fields.
- Offering overrides have their own version/audit contract; not silently folded into catalog history.

**RPC / access**

- Admin Web writes only through `SECURITY DEFINER` RPCs gated by `subjects.write`; revoke `PUBLIC`/`anon`.
- Mobile reads via one chatty-safe RPC e.g. `get_subject_card(p_subject_offering_id)` returning merged typed payload + teacher IDs; validates authenticated student access to that offering; must not leak another group’s override.

**Shared UI**

- Typed `SubjectCardPayload` + `StudentSubjectCardPreview` in `packages/student_ui` (fail-closed; no HTML/JS).
- Admin visual editor (list + form + phone preview) reuses the same preview widget.
- Links editable in 16.1; images/files deferred to 16.2.

### 16.2 Subject files

Private signed subject media for card images/files. No Base64 in DB.
`subject-media` is deployed; further deploys remain owner-gated.

**Status:** implementation Codex **APPROVE_WITH_NOTES** (no open P0/P1);
remote apply and `subject-media` deploy completed. Residual: owner-controlled
physical Storage finalize e2e.

#### Locked contracts (Codex plan)

**Signed-media boundary (not Postgres-minted URLs)**

| Step | Actor | Contract |
|---|---|---|
| request upload | Admin Edge | Re-auth `subjects.write`; reserve upload intent + path; return short-lived signed upload URL |
| finalize upload | Admin Edge + RPC | Verify actual `storage.objects` row (bucket/path/MIME/size) before registering metadata; client-supplied size/MIME/checksum are not authoritative |
| request download | Student/Admin Edge | Re-auth every read; return short-lived signed URL; bind asset↔catalog/offering access |
| cleanup worker | Local Edge/worker | Claim/retry/complete queue; idempotent; never expose paths to clients |

**Asset model**

- Owner XOR: `subject_catalog_id` XOR `subject_offering_id` (real FKs).
- `asset_kind`: at least `hero_image` | `attachment`.
- Version chain keyed by stable `logical_asset_id` (one current version per logical asset).
- Hero: at most one current hero per owner; image MIME only.
- Attachments: multiple independent chains; approved image/document MIME.
- MIME/size whitelist server-side; max 20 MiB (aligned with draft).
- Descriptors in `get_subject_card`: ids + presentation metadata only — never bucket/path/checksum/signed URLs.

**Concurrency / cleanup / delete**

- First insert locks owning `subject_catalog` / `subject_offerings` row (not only empty asset set).
- Owner FKs: prefer `ON DELETE RESTRICT` + audited safe-delete (mandatory cleanup enqueue in the same transaction before metadata removal).
- **Safe-delete rule:** a **current** asset may be deleted directly **only when** its effective catalog/offering presentation is unpublished; deletion enqueues cleanup and removes metadata in one transaction. If the effective presentation is published, require supersede or unpublish first. Historical unreferenced versions remain deletable with cleanup enqueue.
- Download/list auth reuses Stage 16.1 offering access/publication helpers (no drifted reimplementation).
- Permissions: Admin write=`subjects.write`; Admin list/download=`subjects.read` or write; students=authenticated offering access only; revoke `PUBLIC`/`anon`; no direct client Storage DML.

**Card payload / cache**

- `get_subject_card` returns current asset descriptors (hero + attachments) in the same response — not a separate Mobile round-trip.
- Upload intents: short-lived, actor/owner-bound, single-use, finalize-idempotent.
- Signed-URL client cache: store `expiresAt`, user-scoped, refresh before expiry, clear on logout/access denial; never treat expired URL as offline content.

### 16.3 Reference

Managed reference section on the Info tab. No arbitrary HTML/JS.

#### Locked contracts (Codex plan)

1. **Articles** reuse Stage 14 `content_items` with `template_key=reference_article_v1` and placement `reference` only — no separate article table.
2. **Categories SoT:** `reference_categories` (`id`, stable `key`, `title`, `icon_key`, `status`, `sort_order`, `row_version`). Article↔category via FK join table (one category per article).
3. **Schema versions:** new Admin writes use **`schema_version=2`** (no client `category` in payload). Stage 14 **`schema_version=1`** remains readable/valid for compatibility; its `category` string is never identity. Server may denormalize published category title into Mobile/Admin read models.
4. **Publish gates:** published category + placement `reference` + valid payload (v1 or v2) + valid linked assets.
5. **Ordering:** article order = `content_item_placements.sort_order`; category order = concurrency-safe category reorder RPC (expected `row_version`).
6. **Payload:** typed `icon_key`, `short_text`, allowlisted blocks `text|image|file|link|cta` only; optional top-level CTA; no HTML/JS.
7. **Admin auth:** draft save = `content.write` + expected versions; publish/archive/restore = `content.publish`; audience/preview via Stage 14 resolver.
8. **Version/restore:** snapshots include `reference_category_id`. Restore recreates association transactionally with payload/audience/placement, creates a **new** content version, fails loudly if category UUID is missing. Restore-to-draft may keep an archived category; **publish** still requires a **published** category.
9. **Media:** `content_assets` + local **content-media** signed Edge boundary (upload intent → finalize from Storage metadata → authorized download → leased cleanup). Do **not** reuse subject-media ownership/paths; never return storage paths to clients.
10. **Mobile read:** one batched RPC returns visible categories + articles (no N+1; no signed URLs in card payload).
11. **Cache:** user-scoped, cache-first; access denial clears cache; successful empty does **not** resurrect demo; missing RPC may show only explicitly labeled legacy/demo fallback.
12. **Corrections:** `submit_content_correction` only for deliverable **reference** articles (`reference_article_v1` + placement `reference`); concurrency-safe anti-spam (advisory/row lock per reporter); reporter PII never returned to Admin list clients.
13. **Correction lifecycle (exact):** `content_corrections.content_item_id` becomes **nullable** `ON DELETE SET NULL` with **immutable snapshots** (`item_title`, `template_key`, `schema_version` captured at submit). `admin_safe_delete_content` **rejects** while any **open** correction exists for the item. After all corrections are closed, delete may proceed and journal rows remain (with null `content_item_id` + snapshots).
14. **Resolve:** reject requires reason; all resolve/lifecycle actions audited.

**Status:** contracts and implementation Codex **APPROVE**; remote apply and
`content-media` deploy completed. Further apply/deploy/push remains
owner-gated; signed-upload intent/finalize residuals stay explicitly tracked.

---

## 5. Stage 17 — Vacancies

Dedicated tables: `vacancies`, versions, audience junctions, assets, reports, moderation actions.
Status: `draft → submitted → in_moderation → approved/published → expired|archived|rejected`.
User submit never auto-publishes. Demo: `origin=demo` + «Пример» or non-production audience.

**Admin/demo ready-publish (Stage 17.1):** Visual Studio «Опубликовать» on an authored draft (`origin ∈ {admin,demo}` AND `submitted_by IS NULL`) may call `admin_ready_publish_vacancy`, which atomically records `draft → in_moderation → approved → published` (requires `moderation.action|write` + `content.publish`). Any `user_submission` or non-null `submitted_by` stays fail-closed and must use the moderation queue.

---

## 6. Stage 18 — Reviews, points, unified moderation

Extend 13.6 with moderation statuses for publish-after-approve.
`student_points_ledger`: +1 on approve, unique per `review_id`, compensating −1 on violation removal; not money.
Cannot moderate own review. Unified Admin Moderation queue.

---

## 7. Stage 19 — Import Studio

Admin hub + domain validators; template → map → dry-run → diff → confirm apply → batch id → idempotent re-run → safe rollback where possible.
Curriculum chain uses IDs. No auto current-term flip. No Autumn 2026 without owner. Web: RPC/Edge only.

### 7.1 Multi-format academic ingestion

Academic ingestion is one linked flow with three distinct responsibilities:

1. `curriculum_plan`: what subjects and controls belong to each semester;
2. `academic_process_calendar`: when study, session and GIA periods occur for
   a year/program/plan/group audience;
3. `schedule`: concrete lessons and exams inside published process periods.

Locked identity rules:

- `educational_programs` identifies direction + profile + qualification + study
  form independently of admission year;
- `curriculum_plans` identifies one admission cohort and source/version of that
  program;
- groups link explicitly to a reviewed plan;
- plan-backed curriculum rows use a stable source occurrence key and never
  match globally by subject + semester;
- legacy rows with no plan remain readable and are not inferred/backfilled.

Locked group-recognition rules:

- complete group-name aliases and program-code aliases are separate registries;
  a program alias maps directly to `educational_programs.id`;
- durable group identity is educational program + admission year + parallel
  number + an exceptional discriminator; a display name is not identity;
- for the approved pattern `1-СбПГС-2`, the left number is the parallel, the
  middle token is a reviewed program alias, and the right number is the course;
- the client selects `academic_year_id`; the server derives
  `admission_year = academic_year.start_year - course_number + 1`;
- a student record book / login that starts with `26` usually confirms
  admission year 2026; if that prefix disagrees with the course-derived
  year (rare: admitted onto course 2 in the current year), the row fails
  closed and is never merged into the other cohort;
- only Unicode case, spaces, dash variants and approved parentheses variants
  normalize automatically; fuzzy matching and arbitrary letter removal are
  forbidden;
- unknown shape/program, semantic duplicate, inactive program, absent plan or
  multiple reviewed/active plans remain explicit classifications;
- `group_naming_profiles` is not inference truth and is not auto-backfilled;
- Stage 19.1b Slice 1 stores a durable idempotent preview and displays it in
  Admin Web, but cannot create or mutate groups, accounts, enrollments,
  profiles, plans, offerings, group spaces, teams, chats or schedules.

Stage 19.1b Slice 2 apply contract:

- only actionable preview rows may have zero or one durable decision; parser,
  unknown-program, no-plan and conflict rows cannot have a decision;
- exact name/alias is group-selection evidence only; parser, active reviewed
  program, identity, profile, selected plan and maximum existing semester are
  independently snapshotted and revalidated;
- exact/alias requires reuse of its unique group; semantic duplicate allows
  reuse, add-alias, or exceptional create with a normalized discriminator and
  meaningful reason; new candidate requires create with its unique plan;
  ambiguous plan requires create with an explicitly selected candidate plan;
- owner + `groups.write` replaces decisions atomically under deterministic
  locks; duplicate row IDs reject the whole request; preview decision revision,
  decision hash and row version increment and the operation is audited;
- apply requires exact preview ID/row version/payload hash/decision
  revision/hash and a server-derived confirmation token bound to those facts;
- apply locks and revalidates alias/program/identity/profile/plan/max-semester
  snapshots; missing or changed facts fail stale without partial writes;
- reuse may insert an absent identity/profile, retain a compatible active
  profile, or bind a null plan. It never replaces a different plan and blocks
  admission, nominal duration, identity, discriminator or max-semester drift;
- new groups are inserted directly into `groups`, then alias, identity and
  active academic profile are added. `admin_upsert_group` is forbidden because
  it creates group spaces;
- this flow never creates accounts, enrollments, offerings, spaces, teams,
  chats or schedules;
- immutable per-row results record action/group/alias/identity/profile/plan.
  An applied retry succeeds only for the same owner, permission, hashes,
  revision and confirmation and returns the stored result;
- decision/result tables use RLS + FORCE RLS, service-role-only table access,
  and authenticated RPC execution only. Mutating RPCs are `SECURITY DEFINER`
  with `search_path=''` and internal permission checks;
- Admin uses human candidate labels, durable save, candidate-specific
  group/plan selectors, exact-revision confirmation and a plain-Russian result.
  Edits and stale async responses invalidate the local review. Demo apply is
  disabled.

Slice 2 migrations
`20260825202823_stage19_1b_group_recognition_apply` and
`20260825203114_group_recognition_refresh_ambiguity_hotfix` are remote-applied
with Codex **APPROVE**. The rollback-only group decision/apply role-play passed
**23/23** on remote PostgreSQL; all fixtures were rolled back.

Stage 19.1c student-sourced group contract:

- a group appears when a real existing Auth student is imported with a
  parseable group name and a selected `academic_year_id`;
- schedule apply stays disabled and will reuse the same recognition later;
- identity remains program + admission year + parallel; display names of
  different admission years never merge;
- the usual admission year is `academic_year.start_year - course + 1`;
- a record-book/login prefix `YY` usually confirms `2000+YY`; agreement
  binds, disagreement (`record_book_admission_mismatch`) fails closed;
- `students.write` is always required; `groups.write` is required to create
  alias/identity/profile/plan bind; DEFINER does not grant extra rights;
- apply creates groups directly, never via `admin_upsert_group`; spaces
  appear only through the existing enroll path; Auth accounts are not created;
- each student row is an atomic subtransaction: failed enroll must not leave
  a new empty group; idempotency hash includes the academic year.

Locked ingestion rules:

- XLSX, text PDF and scanned image/PDF are separate versioned adapters;
- all extraction output is an editable draft with raw/normalized value,
  parser version, warning/confidence and source page/region;
- coordinate-aware PDF adapters group one source subject with one or more
  semester occurrences and typed assessment records (`exam`, `credit`,
  `graded_credit`, `course_project`, `course_work`, `control_work`);
- aggregate source hours/credits remain subject-level and are never multiplied
  across semester occurrences;
- semester, workload and typed controls remain editable; each material edit
  clears review confirmation and invalidates any prior server preview;
- section headings terminate source row bands; unresolved or duplicate
  assessment markers remain visible blockers and cannot be cleared by ordinary
  review confirmation;
- browser extraction is untrusted; server dry-run owns validation and matching;
- unsupported/scanned sources fail closed to `manual_required` or
  `ocr_unavailable`, never to an empty successful import;
- plan v2 apply consumes only a durable, unexpired preview owned by the caller
  and bound to the exact draft-plan row version and normalized payload hash;
- apply requires source review plus exact plan-code confirmation, is atomic and
  idempotent, never deletes omitted occurrences, and rejects archived subject
  matches;
- extraction never changes current term, offerings, teams or chats.

Academic-process calendar contract:

- one calendar series belongs to an academic year and exactly one audience
  shape: global, educational program, reviewed curriculum plan, or confirmed
  group;
- versions are append-only in practice; published/archived metadata and periods
  are immutable at the database boundary, including concurrent edits;
- course + half-year derive semester server-side; a client semester value is
  ignored;
- global/program audiences fail closed if any resolved plan/group would exceed
  its nominal semesters; no group-name inference is allowed;
- inclusive period overlaps follow the explicit server matrix; equal types
  conflict, study/session may overlap practice, and `other` requires a note;
- browser file hashes are untrusted (`source_verified=false`);
- Admin accepts an image/PDF as the official review source, but Web OCR is not
  claimed; periods remain explicitly editable and server dry-run is mandatory;
- foundation dry-run cannot apply, publish, switch the current term, create
  offerings, or create teams/chats.

---

## 8. Stage 20 — AI (spec only)

File later: `AI_ASSISTANTS_SPEC.md`. Draft-only; human publish; kill-switch; minimize PII; cost limits.

---

## 9. Stage 21 — RF infra (roadmap only)

File later: `RF_INFRA_MIGRATION_ROADMAP.md`.
Caveat: FCM/APNs remain external; VPN independence not promised without physical network test.

---

## 10. Design contract

Same mobile visual language; shared Mobile↔Admin Preview renderer; approved templates only; no raw enum/UUID/JSON in UI; Russian copy; SafeArea; keyboard dismiss; loading/error/empty/success; cache-first; stable images; phone + Admin 1280/1440/1920; a11y; text scale; reduce motion; widget/golden tests for critical templates.

The integrated Admin keeps `VisualEditorShell` as the nontechnical content
workflow (material list + real student phone preview + plain-language
properties) while Academic and Import Studio remain reachable in the same
RBAC-protected navigation.

---

## 11. Security contract

RLS + FORCE RLS; no client DML for privileged ops; DEFINER + `search_path=''`; `auth.uid()`; server RBAC; revoke PUBLIC/anon; minimal EXECUTE; no Web service_role; private signed storage; audit; IDOR protection; archived/hidden excluded from mobile RPCs; server-side audience; never trust client authz payload; cleanup/rollback tests.

---

## 12. Permission matrix (live keys)

| Permission | News | Managed content | Vacancies | Moderation | Import |
|---|---|---|---|---|---|
| `content.read` | ✓ | ✓ | admin list | — | — |
| `content.write` | ✓ | ✓ | admin draft | — | — |
| `content.publish` | ✓ | ✓ | publish | — | — |
| `moderation.read` | — | — | queue | queue | — |
| `moderation.write` / `moderation.action` | — | — | moderate | moderate | — |
| `academic.read` | — | — | — | — | dry-run read |
| `subjects.write` / `teachers.write` / `students.write` / `groups.write` / `terms.manage` | — | — | — | — | domain apply |
| `students.read` | — | audience picker | — | author filter | — |
| authenticated student | published-for-me | published-for-me | published + submit | report | — |

---

## 13. Implementation order

1. Docs gate + Codex APPROVE (this revision).
2. Stage 14 SQL + Dart models/renderer stubs + security tests.
3. Stage 15.1 home promo slice.
4. Stage 15.2 news audience.
5. Stage 15.3 profile feed.
6. Stage 16 foundations.
7. Stage 17–18 foundations.
8. Stage 19 Import Studio dry-run foundation.
9. Stage 20–21 specs only.

Each slice: focused diff → tests → Codex review → fix P0/P1 → APPROVE → local commit → next.

---

## 14. Non-goals this session

Remote apply/deploy/push; full demo production migration; paid AI; RF cutover; rewriting Stage 13 chat/group-actions/news-archive/RBAC without confirmed need.

## 15. Owner direction — 2026-10-28 (proposal under review)

Owner confirmed compliance with Russian law as a mandatory launch constraint.
Proposed entry product: useful educational examples, materials and tools before
optional personal schedule/diary/chat capabilities. No existing feature removal
or public access to current personal-context APIs is approved by this note.
Guest mode and a separate public content projection still require design and
implementation. Hiding a tab never replaces server authorization.

Current targeted audit and evidence:
`docs/SECURITY_AND_PRODUCT_REVIEW_2026_10_28.md`.
Confirmed anonymous grants on non-RLS tables are a launch blocker; the local
app hardening does not resolve production database permissions. Stage 21 remains
planning only, not proof of RF localization. Existing stage checkboxes and
remote apply/deploy/push approval requirements remain unchanged.

## 16. Owner direction — 2026-10-29

Owner prefers one build with useful guest functionality and optional account
features, initially tested with a limited group. Guest entry and public content
projection are not implemented yet; existing personal features stay in scope.
Server-side beta access is required; hiding client UI does not authorize access.
No claim that no-registration or closed beta exempts actual personal-data handling
from Russian law. Full user-flow testing requires an isolated backend with synthetic
accounts; owner confirms only production Supabase currently exists.
See `docs/E2E_TESTING_2026_10_29.md` for scenarios and measured test results.


## Home promo loading follow-up — 2026-10-30

Home promo metadata and media load independently of dashboard/badge queries. Cached metadata starts media hydration immediately; existing bitmap stays visible during same-asset refresh. At most two cards hydrate concurrently; admin home_slot/order remains authoritative. Cold dashboard still uses its existing loading surface until dashboard data arrives.

Metadata cache v3 is scoped by user (anonymous scope is separate), expires after 15 minutes, and preserves successful empty responses. Legacy unscoped metadata is ignored. Dismissing one card preserves other cached placements. Server refresh runs on opening, resume and pull-to-refresh; administrative edits are not promised as instantaneous Realtime delivery.

Home opts into persistent content image bytes: separate temporary cache content_media_images_v1, up to 24 entries / 16 MiB. Identity includes user, immutable asset ID and content version; grant expiry bounds both RAM and disk use. A new signed grant invalidates previous RAM bytes; 401/403 clears captured asset cache. Account changes during preferences, signed-download RPC or disk writes must never return bytes/grants to the new session. Signed URLs remain outside byte-cache identity. Replacement asset IDs remove the previous bitmap immediately.

Validation: test/home_promo_loading_test.dart exercises cached hydration while dashboard, badge and remote promo are pending; media tests cover fresh service disk reads, user/version/expiry isolation and account-switch races. No production changes or publication required.


### 2026-10-30: предметы из расписания без учебного плана

Официальный импорт `admin_save_rasp_schedule_run` выполняет серверное сопоставление после вставки занятий. Используются нормализация суффиксов занятий, точные канонические названия и алиасы; сходство >=0.65 служит только сигналом ручной проверки. При отсутствии проверенного плана допускается создание draft canonical и offering без выдуманных часов/кредитов. При действующем reviewed/active плане недостающий offering остаётся на проверку. Конфликт периода/семестра/имени/старой команды не разрешается автоматически.

Область обработки — группа и ограниченный диапазон дат; manual bind дополнительно ограничен нормализованным названием. Глобальная транзакционная advisory-блокировка и существующие unique indexes защищают повторный/параллельный импорт. После конфликтной вставки повторно проверяются связи. Private helper закрыт от клиентов; публичные RPC проверяют административные права. No-term/ambiguous/near-typo не создают сущности. Dry-run не пишет, NULL запрещён.

Экран администратора «Предметы → Из расписания» позволяет явно выбрать канонический предмет без учебного плана. Ошибка сохраняет строку и допускает повтор; неполное сопоставление не выдаётся за полный успех. Успешный алиас действует на последующие импорты.

Чат создаётся только для назначенного текущего academic term, с членством через active enrollment/group_id. Старые чаты не переназначаются. Периоды 2026/27 добавлены по согласованным номинальным границам Sep1/Feb1, с is_current=false и auto_activation_enabled=false. Исторический календарь не изменяется. Прямые SQL/REST-вставки занятий вне официального импорта требуют отдельного запуска admin_sync_schedule_subjects; новый row-trigger не добавлен.

Гостевая «База» для выбранной группы сверяет опубликованные предметы с подтверждёнными связями занятий в текущем учебном периоде. План остаётся источником учебных и производственных практик и используется целиком в рамках текущего периода, пока у расписания нет подтверждённых связей. Если часть связей подтверждена, предметы без связи не добавляются по догадке. Связь с черновиком подтверждает, что расписание найдено, но сам черновик не показывается гостю. Сверка выполняется при чтении и не изменяет импорт, учебный план или чаты. Миграция `20261104154646_guest_group_subjects.sql` применена к основной базе 4 ноября 2026 года. В текущем периоде у обеих публичных групп пока нет занятий и активных привязок предметов, поэтому гостевой запрос возвращает пустой список.


### 2026-10-30: progressive Home/Profile loading

Home no longer waits for an aggregate dashboard before painting. Profile, schedule, group deadlines, news and assignment/team requests start independently; cached profile is accepted only for the current non-null auth UID. Up to four assignment requests run concurrently. Each completed section updates a single accumulated snapshot; previously rendered data remains during refresh. Pending/error labels distinguish unknown data from confirmed empty schedule/tasks. News metadata is emitted before images finish.

Home refreshes coalesce within an account only, with an 18-second attempt deadline and generation invalidation. A stuck attempt releases retry; news/profile/promo reads have 12-second limits, schedule/assignment/deadline work 15 seconds. These are upper bounds on stalled work, not normal display delays. Late callbacks from old attempts/accounts cannot replace current content. Optional strict repository reads keep the Home error state instead of treating a failed fetch as empty.

After admission, Home joins the bounded local profile, schedule, assignment,
news, and promotional snapshots before its first dashboard frame. The ordinary
iOS route reads verified promotional metadata and images from the scoped Home
SQLite store. The offline route uses the same prepared presentation with its
own cached-read permit. An authorized saved promotional image does not need a
new signed URL to appear. Session admission still precedes protected content.

The signed-in Home checks the account's saved news before its initial dashboard
frame. Local seed and decode each have a time limit. The first four cached
covers are prepared with the rendered cards' image cache keys.
The first Home frame can use prepared local covers while the live request is
still pending. An unanswered feed uses a fixed-height section. If no news can
be shown, its status changes in place and the section is absent on the next
visit. The mounted tab and ready covers are reused on return. On refresh, the
same publication and image path can retain a proven cover while verifying a
new revision. Server denial, permission change and manual cache clearing release
the corresponding cached snapshot. The guest feed keeps its existing placement
behavior. Each section still follows its publication and session checks.

The existing ready promo snapshot remains during replacement downloads and
decode. A successful placement listing removes unlisted IDs before asset
downloads. The remaining verified cards stay visible through temporary media
errors. The committed replacement contains the prepared card images and icons.
Live-only navigation remains subject to the online route and session policy.

Ordinary online Home can also prepare news covers from its verified SQLite
snapshot. The saved publication must already be in the current account's
local listing. The cover comes from the same publication and exact Storage
path. A verified row with a strictly newer update time can replace that
publication's presentation and cover together. The temporary image index
continues to enforce suppression, including after a file has been evicted.
The reader reuses the verified copy under the same checks.

The July welcome publication can use the shipped copy of its public cover
after the current feed or authorized offline snapshot confirms the exact
publication, Storage path and revision. A fresh installation uses the local
cover as soon as it receives the publication metadata. No article is created
from the asset alone. Home still loads without waiting for the news request.
The welcome card and tap target appear with the decoded frame, and a tap can
reuse that frame in the reader. Other editions of this publication and other
articles keep their text and reader navigation available on image failure.
Clearing downloaded copies leaves the packaged JPEG in place. It can only be
shown again when the welcome publication is still eligible to appear.

Profile settings show the size of the replaceable image cache when measured
and offer one clear action. This action preserves conversations, drafts,
profile data and downloaded or explicitly saved offline files. Inventory
refresh on resume and the internal image cache budget continue to run.

Team message text can contain a `studentplatform://chat/<uuid>` link to a
main chat. The in-app tap uses `content_resolve_chat_cta` for the exact chat ID
and keeps the source route and session valid throughout navigation. The
destination checks send access separately from the capabilities of composer
actions such as proposing an assignment.

Profile paints its validated local header before session refresh finishes; authentication and password policy remain in the outer auth flow. Two profile cards hydrate concurrently; each card starts image and icon requests together and paints each asset independently. Profile opts into the existing account/asset/version-scoped persistent media cache with unchanged grant expiry checks. No database permissions or server schema changes are part of this performance fix.


Startup follow-up: Firebase and local-notification initialization is scheduled after the first frame and shared through a single-flight initializer; handled failures release the flight and reset PushSessionHost for resume retry. Authenticated push still waits for initialization before initial-message capture. Captured-session checks guard delayed initialization and initial-message stash. Splash no longer includes a fixed 600 ms delay. Auth/password checks and disk-cache preparation remain before protected content. Profile/debug instrumentation measures Dart startup stages separately from Android process startup.

Cold-start follow-up: Splash restores the session and routes through the existing authoritative async GoRouter password-policy gate, without duplicating its live read or preloading unused AppSession profile state. Native Android uses the portrait lock already in the manifest; other platforms retain the awaited orientation request. New tests cover valid/expired/rejected/missing session, pending/failed/password-change route authorization, and deferred assignment-push navigation with a separate destination gate. No server access rules or FCM delivery handlers change. Full startup numbers and limitations are recorded in docs/COLD_START_2026_10_30.md; no physical-device/FCM or stage completion is implied.

Mobile media/startup follow-up: Home/Profile image promos are withheld until main image bytes are ready; empty loading state never restores the initial demo. Text variants remain available, slot/order preserved, Home promo entrance fade removed. Home impressions require a ready rendered card intersecting the active route's viewport. Validated own avatar is asynchronously prefetched and uses account + complete URL cache identity only for our public avatars origin/path (only optional version query v); other URLs retain prior NetworkImage behavior. Media invoke/GET each have a 12-second network deadline; late timed-out responses cannot persist. UI Firebase single-flight waits for first rasterization rather than the earlier framework callback; background handlers and initial-message session checks remain intact. Physical-device tail latency and FCM transport are not marked complete; evidence is in docs/STARTUP_MEDIA_2026_10_30.md.

News cover follow-up: bounded six-worker media loading publishes each immutable ready snapshot independently, outside the dashboard deadline. Existing account/generation checks and disk cache keys remain. One-build guest/auth screen mapping is proposed in docs/GUEST_CURRENT_SCREENS_2026_10_30.md; it preserves the current five tabs and is not an implemented authorization change or a 152-FZ exemption.

Guest first slice: /guest uses the same five-tab NavigationScreen with device-only workspace; authenticated routes keep the live password guard. Guest Learning is an explicit login gate to existing teams/chats per owner clarification. Three bundled starter materials, favorites, Profile notes and a local calendar plan work without personal RPC. Public server feeds and automatic group timetable are not implemented/exposed. See GUEST_MODE_IMPLEMENTATION_2026_10_30.md for scope, tests and release limitations.

Guest visual follow-up: preserve existing app composition, lilac/mint cards and five-tab shell. Shared news presentation and MiniCalendar are reused; the guest catalogue remains a clearly labelled bundled starter collection. Base search filters its favorites while Profile favorites are independent of that query. Guest palette explicitly stays light, including after a dark account. At widths below 360 the calendar places week arrows above dates to avoid overflow. Public backend scope and authenticated access checks are unchanged.

Superseding visual correction: no separate guest header or Home/Profile composition. Original section headers/menu/empty state are shared with authenticated screens; guest uses StudentHomeView, StudentProfileScreenPreview, InfoSubjectCard and StudentTeamTile with guest data/callbacks. The app theme replaces the separate guest seed. Header extraction passed zero-difference RGBA comparisons against the previous source; existing visual goldens were not updated. Personal content and public server feeds remain distinct from presentation parity.

Guest account explanation (2026-10-30): protected guest actions open a shared explanation before authentication, with login, existing account-provisioning flow, and return to original guest tab. No backend identity is created. User chose device-local guest memory. Public news/group schedule and guest profile simplification remain pending.

2026-10-30 guest public slice: real explicitly guest-visible news + independent cached covers; private group publication allowlist, device-local group selection and bounded public timetable; guest profile excludes diary/favorites/device notes, map works. Learning explains account features. Details and runtime evidence: docs/GUEST_PUBLIC_RUNTIME_2026_10_30.md. No automatic guest auth/server identity. Existing groups write-grant risk remains open.


2026-10-30 follow-up: groups client DML/DDL-like table privileges and column write grants revoked; RLS enabled with authenticated read policy. Existing capability-checked SECURITY DEFINER admin/import flows remain. Actual admin UI create/rename and guest API verified; disposable fixtures removed. Guest Base now shares the original three-way selector (Subjects / Reference / Vacancies), with account explanation under info icon only; fabricated bundled material cards removed. Selection survives tab changes. Public catalogue endpoints/content are not implemented in this slice; these guest sections currently show account gates. Evidence: GUEST_PUBLIC_RUNTIME_2026_10_30.md.

2026-11-06 product decision: defer the student-facing points feature. The mobile profile does not request or display points, and review screens do not promise points. Existing ledger, server behavior, administrative functionality, and historical acceptance records remain unchanged; restoring the UI requires a separate product decision.

Historical note, 2026-10-30: the guest Base catalogue introduced an explicit guest_visible projection, shared cards and detail views, search and bounded pagination; the initial review counted 27 subjects, 6 reference articles and 4 draft jobs. These counts and the initial all-groups behavior are historical and are superseded by the later group-scoped decision above. Personal curriculum remained gated; no public attachments or employer contacts were included. See GUEST_CATALOG_DESIGN_2026_10_30.md.

At that review, the guest-publication admin checkbox remained pending, and the profile/login visual refinements preserved authentication logic. These are historical observations, not claims about the current checkbox state.

Уточнение профиля 30.10.2026: сохраняется исходная центрированная шапка с круглой аватаркой через StudentProfileScreenPreview. Промокарточка вместо шапки отклонена владельцем; исходная композиция восстановлена.
