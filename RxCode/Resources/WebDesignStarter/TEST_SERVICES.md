# Design Studio test data

Enable Database, Cache or Test Users in Test Services. An unmodified starter switches from its counter to a sample browser when you enable any service. Add a table with a primary key, insert a record, then choose Edit beside the record in the preview. Choose Cache to look up a key or Test Users to sign in.

Import `{ studio }` from `@/lib/rxStudio` in a client component. Call its async methods in effects or event handlers. The bridge is available only in the Studio preview's main document. Route checks run against a separate verification launch. Server components, Next route handlers, builds, embedded frames, and external browsers have no access to these APIs. Outside Studio, `studio.services()` resolves to an empty array. Keep sample states available for disabled services, missing tables, and an unavailable cache.

## Records

```ts
import { studio } from "@/lib/rxStudio";

const enabled = await studio.services(); // Any subset of "database", "cache", "users".
const tables = await studio.database.tables(); // Each has name and readOnly.
const page = await studio.database.rows("notes", 20, 0); // limit, offset
const row = page.rows[0];
if (row && !page.readOnly) {
  await studio.database.update("notes", row, { title: "Revised" });
}
```

`rows` returns columns, rows, readOnly and hasMore. Each row contains values, an opaque id and a revision. Pass a freshly read row to `update(table, row, values)` and `delete(table, row)`. Use `insert(table, values)` for a new record. Omit fields to keep defaults on insert or unchanged fields on update. Empty text is `""`, SQL NULL is `null`, blobs are `{blob: base64}`, and large integers use `{integer: decimalString}`. Refresh the row after every change. Respect generated columns and read-only tables or views.

## Cache

```ts
const batch = await studio.cache.scan("0", "cart");
const entry = await studio.cache.get("cart:1");
await studio.cache.set("cart:1", { type: "list", value: ["tea", "milk"] }, 60000);
await studio.cache.delete("cart:1");
```

Pass the returned cursor to `scan(cursor, search)` until it equals `"0"`, including after empty batches. Entries include key, type and ttl in milliseconds. A missing or expired key returns `null` from `get`. Values use a string for string, a string array for list and set, a field-to-string object for hash, and a member-to-score object for zset. Treat other types as read-only. The third parameter of `set` is a positive TTL in milliseconds, or -1 (default) for no expiry. Pass `"exists"` as a fourth argument when editing to avoid recreating an expired key. Pass `"missing"` to insert only.

## Test accounts

```ts
const profile = await studio.users.signIn(username, password);
const current = await studio.users.current();
await studio.users.signOut();
```

Profiles include id, username and an optional avatar data URL. Use test credentials only. Studio maintains sign-in state for the lifetime of the preview launch, including page reloads. Keep passwords out of URLs, logs, source files and browser storage. Handle error.code `invalidCredentials` and `expiredSession` by presenting the sign-in form. Account management is available only in Test Services.

## Containers

`await studio.containers.list()` returns the plan's running, connected services as an array of `{name, host: "127.0.0.1", port}`. Verification receives an empty array. Only connect to the returned loopback addresses. HTTP services need to allow cross-origin requests from the local preview origin. Keep a sample state for unavailable services.

## Refresh and verification

Database and cache operations and sign-in can fail. Handle rejected promises, including `disabled`, `revoked`, `failed` and `stale`. Every page pins its service versions at startup. Studio reloads the page after editor changes. If a delayed save reports stale data, reload, read the records again and ask the user to review their edit before saving. Never automatically replay a write after a reset.

Verification uses disposable service data seeded from the database baseline and configured fixtures. Save a database baseline to exercise a populated screen during verification. Studio starts the verified build in a fresh server and browser with the plan's working data. Code that writes on mount will also run when the preview opens, so perform mutations in response to user actions.
