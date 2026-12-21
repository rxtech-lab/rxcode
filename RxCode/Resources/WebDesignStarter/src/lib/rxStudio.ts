// Browser-only API. Design Studio injects the bridge before each page loads.
// In a plain browser, services() returns [] so the UI can use local sample state.
export type Service = "database" | "cache" | "users";
export type Value = string | number | null | { blob: string } | { integer: string };
export type Values = Record<string, Value>;
export type Row = { id: Values | null; revision: string; values: Values };
export type Page = {
  readOnly: boolean;
  hasMore: boolean;
  columns: {
    name: string; type: string; nullable: boolean;
    primary: boolean; generated: boolean; defaulted: boolean;
  }[];
  rows: Row[];
};
export type Profile = { id: string; username: string; avatar?: string };
type Key = { key: string; type: string; ttl: number };
type Entry =
  | { type: "string"; value: string }
  | { type: "list" | "set"; value: string[] }
  | { type: "hash"; value: Record<string, string> }
  | { type: "zset"; value: Record<string, number> };

type Bridge = { call<T>(operation: string, args?: object): Promise<T> };

async function call<T>(operation: string, args?: object): Promise<T> {
  const bridge = typeof window === "undefined" ? undefined :
    (window as Window & { rxStudio?: Bridge }).rxStudio;
  if (!bridge) {
    if (operation === "services") return [] as T;
    throw Object.assign(new Error("Open this page in Design Studio."), { code: "disabled" });
  }
  return bridge.call<T>(operation, args);
}

export const studio = {
  services: () => call<Service[]>("services"),
  containers: {
    list: () => call<{ name: string; host: "127.0.0.1"; port: number }[]>("containers.list"),
  },
  database: {
    tables: () => call<{ name: string; readOnly: boolean }[]>("database.tables"),
    rows: (table: string, limit = 50, offset = 0) => call<Page>("database.rows", { table, limit, offset }),
    insert: (table: string, values: Values) => call<{ changed: number }>("database.insert", { table, values }),
    update: (table: string, { id, revision }: Row, values: Values) =>
      call<{ changed: number }>("database.update", { table, id, revision, values }),
    delete: (table: string, { id, revision }: Row) =>
      call<{ changed: number }>("database.delete", { table, id, revision }),
  },
  cache: {
    scan: (cursor = "0", search = "") => call<{ cursor: string; entries: Key[] }>("cache.scan", { cursor, search }),
    get: (key: string) => call<(Key & { value: unknown }) | null>("cache.get", { key }),
    set: (key: string, entry: Entry, ttl?: number, condition?: "exists" | "missing") =>
      call<boolean>("cache.set", { key, ...entry, ttl, condition }),
    delete: (key: string) => call<boolean>("cache.delete", { key }),
  },
  users: {
    signIn: (username: string, password: string) => call<Profile>("users.signIn", { username, password }),
    signOut: () => call<boolean>("users.signOut"),
    current: () => call<Profile>("users.current"),
  },
};
