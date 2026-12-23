"use client";

import { useEffect, useState, type ReactNode } from "react";
import { studio, type Service, type Profile, type Page, type Row } from "@/lib/rxStudio";

const field = "w-full min-w-0 rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm";
const action = "shrink-0 whitespace-nowrap rounded-lg bg-slate-900 px-4 py-2 text-sm font-medium text-white disabled:opacity-50";
const labels = { database: "Database", cache: "Cache", users: "Test Users" };
const message = (error: unknown) => error instanceof Error ? error.message : "Try again.";

export function StarterServices({ children }: { children: ReactNode }) {
  const [services, setServices] = useState<Service[]>([]);
  const [selected, select] = useState<Service>();
  const [error, setError] = useState("");
  useEffect(() => {
    studio.services().then(names => {
      const available = (Object.keys(labels) as Service[]).filter(name => names.includes(name));
      setServices(available);
      select(available[0]);
    }).catch(error => setError(message(error)));
  }, []);

  if (error) return <p role="alert">{error}</p>;
  if (!selected) return children;
  return (
    <section data-rxcode-id="sample-browser" className="rxcode-starter-surface space-y-5 rounded-2xl p-6">
      <nav aria-label="Samples" className="flex flex-wrap gap-1 border-b border-slate-200">
        {services.map(name => (
          <button key={name} onClick={() => select(name)} aria-current={selected === name}
            className={"border-b-2 px-3 pb-3 text-sm font-semibold " + (selected === name ?
              "border-slate-900 text-slate-950" : "border-transparent text-slate-500")}>
            {labels[name]}
          </button>
        ))}
      </nav>
      {selected === "database" ? <Records /> : selected === "cache" ? <Cache /> : <Account />}
    </section>
  );
}

function Records() {
  const [tables, setTables] = useState<string[]>([]);
  const [table, select] = useState("");
  const [page, show] = useState<Page>();
  const [editing, edit] = useState<Row>();
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");
  useEffect(() => {
    studio.database.tables().then(items => {
      setTables(items.map(item => item.name));
      select(items[0]?.name ?? "");
    }).catch(error => setError(message(error)));
  }, []);
  useEffect(() => {
    if (!table || editing) return;
    let active = true;
    studio.database.rows(table, 20).then(result => {
      if (active) show(result);
    }).catch(error => { if (active) setError(message(error)); });
    return () => { active = false; };
  }, [table, editing]);

  if (editing && page) {
    const editable = page.columns.filter(column => !column.generated);
    return (
      <dialog ref={node => { if (node && !node.open) node.showModal(); }}
        className="w-96 rounded-2xl p-6 shadow-xl backdrop:bg-slate-900/30" onCancel={() => edit(undefined)}>
        <form className="space-y-4" onSubmit={async event => {
          event.preventDefault();
          const form = new FormData(event.currentTarget);
          const values = Object.fromEntries(editable.map(({ name }, index) =>
            [name, form.get(String(index)) === display(editing.values[name]) ?
              editing.values[name] : String(form.get(String(index)))]));
          try {
            setSaving(true);
            await studio.database.update(table, editing, values);
            setError("");
            edit(undefined);
          } catch (error) { setError(message(error)); }
          finally { setSaving(false); }
        }}>
          <h2 className="text-lg font-semibold">Edit row in {table}</h2>
          {editable.map(({ name }, index) => <label key={name} className="block text-sm">{name}
            <input className={field} name={String(index)} defaultValue={display(editing.values[name])}
              readOnly={typeof editing.values[name] === "object" && editing.values[name] !== null} />
          </label>)}
          {error && <p role="alert">{error}</p>}
          <div className="flex justify-end gap-4">
            <button type="button" onClick={() => { setError(""); edit(undefined); }}>Cancel</button>
            <button disabled={saving} className={action}>{saving ? "Saving…" : "Save"}</button>
          </div>
        </form>
      </dialog>
    );
  }

  return <>
    {tables.length > 0 && <select aria-label="Table" className={field} value={table} onChange={event => {
      setError(""); show(undefined); select(event.target.value);
    }}>{tables.map(name => <option key={name}>{name}</option>)}</select>}
    {error ? <p role="alert">{error}</p> : !page?.rows.length ?
      <p className="text-sm text-slate-500">Add a sample row in Test Services to see it here.</p> :
      <div className="overflow-auto">
        <table className="w-full text-left text-sm">
          <thead className="text-slate-500"><tr>
            {page.columns.map(column => <th key={column.name} className="p-2">{column.name}</th>)}
          </tr></thead>
          <tbody>{page.rows.map((row, index) => <tr key={index} className="border-t border-slate-200">
            {page.columns.map(({ name }) => <td key={name} className="max-w-64 truncate p-2">{display(row.values[name])}</td>)}
            {!page.readOnly && <td className="text-right"><button className="font-medium text-blue-700" onClick={() => edit(row)}>Edit</button></td>}
          </tr>)}</tbody>
        </table>
        {page.hasMore && <p className="text-xs text-slate-500">Showing the first 20 records</p>}
      </div>}
  </>;
}

function display(value: unknown) {
  if (value === null) return "NULL";
  if (typeof value === "object") return JSON.stringify(value);
  return String(value);
}

function Cache() {
  const [result, show] = useState("");
  return <>
    <form className="flex gap-2" onSubmit={async event => {
      event.preventDefault();
      try {
        const entry = await studio.cache.get(String(new FormData(event.currentTarget).get("key")));
        show(entry ? display(entry.value) : "Key missing or expired.");
      } catch (error) { show(message(error)); }
    }}>
      <input className={field} aria-label="Cache key" name="key" placeholder="Cache key" required />
      <button className={action}>Look up</button>
    </form>
    <output className="block break-words">{result}</output>
  </>;
}

function Account() {
  const [profile, setProfile] = useState<Profile>();
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(true);
  useEffect(() => {
    studio.users.current().then(setProfile).catch(error => {
      if (error.code !== "expiredSession") setError(message(error));
    }).finally(() => setBusy(false));
  }, []);

  return <div className="mx-auto max-w-xs">
    {profile ? <div className="flex items-center gap-3">
      {profile.avatar && <img className="size-10 rounded-full" src={profile.avatar} alt="" />}
      <strong className="grow">{profile.username}</strong>
      <button className={action} onClick={async () => {
        try { await studio.users.signOut(); setProfile(undefined); setError(""); }
        catch (error) { setError(message(error)); }
      }}>Sign out</button>
    </div> : <form className="space-y-3" onSubmit={async event => {
      event.preventDefault();
      const form = new FormData(event.currentTarget);
      event.currentTarget.reset();
      setBusy(true);
      try {
        setProfile(await studio.users.signIn(String(form.get("username")), String(form.get("password"))));
        setError("");
      } catch (error) { setError(message(error)); }
      finally { setBusy(false); }
    }}>
      <h2 className="text-lg font-semibold">Sign in with a test account</h2>
      <input className={field} name="username" autoComplete="off" aria-label="Username" placeholder="Username" required />
      <input className={field} name="password" autoComplete="off" aria-label="Password" type="password" placeholder="Password" required />
      <button className={action + " w-full"} disabled={busy}>Sign in</button>
    </form>}
    {error && <p className="mt-3 text-sm text-red-700" role="alert">{error}</p>}
  </div>;
}
