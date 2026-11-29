"use client";
import { useEffect, useMemo, useRef, useState } from "react";
import { api, blobUrl } from "@/lib/api";
import { useApi } from "@/hooks/useApi";
import { Badge, Btn, Card, EmptyState, ErrorNote, PageHeader, Progress, useAsyncAction } from "@/components/ui";

type Opts = { styles: string[]; music: string[]; max_photos: number; duration_s: [number, number] };
type Item = { id: string; status: string; stage: string; progress: number; created: string; error: string | null; topic: string; style: string };
type Detail = Item & { simulated?: boolean; plan?: { title: string; caption: string; hashtags: string[]; scenes: { headline: string; narration: string }[] }; result?: { duration: number; voiceover: boolean; music: string; warnings: string[] } };

const STYLE_HINT: Record<string, { grad: string; hint: string }> = {
  trending: { grad: "from-pink-500 via-orange-400 to-yellow-300", hint: "Fast cuts, bold pops" },
  lofi: { grad: "from-rose-300 via-purple-400 to-indigo-500", hint: "Calm, dreamy" },
  educational: { grad: "from-sky-500 via-cyan-400 to-blue-600", hint: "Clear and steady" },
  motivational: { grad: "from-amber-400 via-orange-500 to-stone-800", hint: "Cinematic, punchy" },
  storytelling: { grad: "from-fuchsia-500 via-purple-500 to-indigo-700", hint: "Soft and narrative" },
  promo: { grad: "from-teal-400 via-emerald-400 to-yellow-300", hint: "Bright and energetic" },
};

function PhoneFrame({ children }: { children: React.ReactNode }) {
  return (
    <div className="mx-auto w-[260px] rounded-[2.2rem] border border-line bg-black p-2 shadow-2xl shadow-black/50">
      <div className="relative aspect-[9/16] overflow-hidden rounded-[1.7rem] bg-slate-900">
        <div className="absolute left-1/2 top-2 z-10 h-4 w-16 -translate-x-1/2 rounded-full bg-black" />
        {children}
      </div>
    </div>
  );
}

function Thumbs({ files, onRemove }: { files: File[]; onRemove: (i: number) => void }) {
  const urls = useMemo(() => files.map((f) => URL.createObjectURL(f)), [files]);
  useEffect(() => () => urls.forEach(URL.revokeObjectURL), [urls]);
  return (
    <div className="flex flex-wrap gap-2">
      {urls.map((u, i) => (
        <div key={u} className="group relative h-16 w-9 overflow-hidden rounded-md border border-line">
          {/* eslint-disable-next-line @next/next/no-img-element */}
          <img src={u} alt={`photo ${i + 1}`} className="h-full w-full object-cover" />
          <span className="absolute bottom-0 left-0 bg-black/70 px-1 text-[10px]">{i + 1}</span>
          <button onClick={() => onRemove(i)} aria-label="Remove photo" className="absolute right-0 top-0 hidden bg-black/80 px-1 text-[10px] group-hover:block">✕</button>
        </div>))}
    </div>
  );
}

function Player({ id }: { id: string }) {
  const [src, setSrc] = useState<string | null>(null);
  useEffect(() => {
    let u: string | null = null;
    blobUrl(`/reels/${id}/video`).then((x) => { u = x; setSrc(x); }).catch(() => setSrc(null));
    return () => { if (u) URL.revokeObjectURL(u); };
  }, [id]);
  if (!src) return <PhoneFrame><div className="flex h-full items-center justify-center text-sm text-slate-400">Loading video…</div></PhoneFrame>;
  return (
    <div className="space-y-3">
      <PhoneFrame><video src={src} controls autoPlay loop playsInline className="h-full w-full object-cover" /></PhoneFrame>
      <a href={src} download={`reel-${id}.mp4`} className="block text-center text-sm text-sky-400 underline">Download MP4</a>
    </div>
  );
}

export default function Reels() {
  const { data: opts } = useApi<Opts>("/reels/options");
  const { data: list, reload } = useApi<Item[]>("/reels", 3000);
  const [sel, setSel] = useState<string | null>(null);
  const { data: detail } = useApi<Detail>(sel ? `/reels/${sel}` : null, 2000);
  const { err, busy, run } = useAsyncAction();
  const [f, setF] = useState({ topic: "", style: "trending", style_notes: "", duration_s: 30, music: "auto", voiceover: true, captions: true });
  const [files, setFiles] = useState<File[]>([]);
  const fileRef = useRef<HTMLInputElement>(null);
  const max = opts?.max_photos ?? 12;
  const caption = detail?.plan ? `${detail.plan.caption}\n\n${detail.plan.hashtags.map((h) => `#${h}`).join(" ")}` : "";

  const submit = () => run(async () => {
    const fd = new FormData();
    Object.entries(f).forEach(([k, v]) => fd.append(k, String(v)));
    files.forEach((p) => fd.append("photos", p));
    const r = await api<{ id: string }>("/reels", { method: "POST", body: fd });
    setSel(r.id); setFiles([]); if (fileRef.current) fileRef.current.value = ""; reload();
  }, "Reel queued");

  return (
    <div className="space-y-5">
      <PageHeader title="Instagram Reels" desc="Any topic (plus optional photos) becomes a 9:16 video with narration, captions and music." />
      <ErrorNote msg={err} />
      <div className="grid gap-5 lg:grid-cols-2">
        <Card title="Create a reel">
          <div className="grid gap-3">
            <label className="text-sm">Topic<input value={f.topic} maxLength={300} placeholder="e.g. 3 habits that make studying easier" onChange={(e) => setF({ ...f, topic: e.target.value })} /></label>
            <div className="grid grid-cols-2 gap-3">
              <div className="col-span-2 text-sm">Style
                <div className="mt-1 grid grid-cols-3 gap-2">
                  {(opts?.styles ?? ["trending"]).map((s) => (
                    <button type="button" key={s} onClick={() => setF({ ...f, style: s })} aria-pressed={f.style === s}
                      className={`overflow-hidden rounded-lg border text-left transition ${f.style === s ? "border-sky-400 ring-2 ring-sky-400/40" : "border-line hover:border-slate-500"}`}>
                      <div className={`h-6 bg-gradient-to-r ${STYLE_HINT[s]?.grad ?? "from-slate-500 to-slate-700"}`} />
                      <div className="px-2 py-1"><div className="text-xs font-medium capitalize">{s}</div><div className="text-[10px] text-slate-400">{STYLE_HINT[s]?.hint}</div></div>
                    </button>))}
                </div>
              </div>
              <label className="col-span-2 text-sm">Music<select value={f.music} onChange={(e) => setF({ ...f, music: e.target.value })}>{(opts?.music ?? ["auto"]).map((s) => <option key={s}>{s}</option>)}</select></label>
            </div>
            <label className="text-sm">Extra direction (optional)<input value={f.style_notes} maxLength={400} placeholder="funny, for beginners, Gen-Z tone…" onChange={(e) => setF({ ...f, style_notes: e.target.value })} /></label>
            <label className="text-sm">Length: {f.duration_s}s<input type="range" min={opts?.duration_s[0] ?? 10} max={opts?.duration_s[1] ?? 90} step={5} value={f.duration_s} onChange={(e) => setF({ ...f, duration_s: +e.target.value })} /></label>
            <div className="flex gap-5 text-sm">
              <label className="flex items-center gap-2"><input type="checkbox" checked={f.voiceover} onChange={(e) => setF({ ...f, voiceover: e.target.checked })} />Voiceover</label>
              <label className="flex items-center gap-2"><input type="checkbox" checked={f.captions} onChange={(e) => setF({ ...f, captions: e.target.checked })} />Captions</label>
            </div>
            <label className="text-sm">Photos (optional, up to {max})
              <input ref={fileRef} type="file" accept="image/jpeg,image/png,image/webp" multiple onChange={(e) => setFiles(Array.from(e.target.files ?? []).slice(0, max))} /></label>
            {files.length > 0 && <><Thumbs files={files} onRemove={(i) => setFiles(files.filter((_, j) => j !== i))} /><p className="text-xs text-slate-400">{files.length} photo(s), used in order.</p></>}
            <Btn onClick={submit} loading={busy} disabled={busy || f.topic.trim().length < 3} icon="film">Generate reel</Btn>
            <p className="text-xs text-slate-400">Scripts are not fact-checked. Review before posting; download the MP4 and upload it to Instagram.</p>
          </div>
        </Card>
        <Card title="Preview">
          {!sel || !detail ? <p className="text-sm text-slate-400">Select or create a reel.</p> : (
            <div className="space-y-3">
              <div className="flex items-center gap-2 text-sm"><Badge s={detail.status} />{detail.simulated && <span className="text-amber-400">Template script (LLM is mock)</span>}</div>
              {detail.status === "done" ? <Player key={sel} id={sel} /> : detail.status === "error" ? <ErrorNote msg={detail.error} /> : <div className="space-y-1"><PhoneFrame><div className="flex h-full flex-col items-center justify-center gap-3 bg-gradient-to-b from-indigo-950 to-slate-900 p-4 text-center"><div className="h-8 w-8 animate-spin rounded-full border-2 border-sky-400 border-t-transparent" /><p className="text-xs capitalize text-slate-300">{detail.stage || "Starting"}…</p></div></PhoneFrame><Progress v={detail.progress} active /></div>}
              {detail.result?.warnings.map((w) => <p key={w} className="text-xs text-amber-400">{w}</p>)}
              {detail.plan && (
                <details className="text-sm" open><summary className="cursor-pointer">Script and caption</summary>
                  <p className="mt-2 font-medium">{detail.plan.title}</p>
                  <div className="mt-2 space-y-2">{detail.plan.scenes.map((s, i) => (
                    <div key={i} className="flex gap-3 rounded-lg border border-line p-2">
                      <span className="flex h-6 w-6 shrink-0 items-center justify-center rounded-full bg-sky-500/20 text-xs text-sky-300">{i + 1}</span>
                      <div><div className="font-medium">{s.headline}</div><div className="text-slate-400">{s.narration}</div></div>
                    </div>))}</div>
                  <p className="mt-3 whitespace-pre-wrap">{caption}</p>
                  <button onClick={() => navigator.clipboard.writeText(caption)} className="mt-1 text-xs text-sky-400 underline">Copy caption + hashtags</button>
                </details>)}
            </div>)}
        </Card>
      </div>
      <Card title="Your reels">
        {!list?.length ? <EmptyState icon="film" title="No reels yet" hint="Create your first one above." /> : (
          <div className="divide-y divide-line">{list.map((r) => (
            <button key={r.id} onClick={() => setSel(r.id)} className={`flex w-full items-center justify-between gap-3 py-2 text-left text-sm ${sel === r.id ? "text-sky-400" : ""}`}>
              <span className="truncate">{r.topic} <span className="text-slate-400">· {r.style}</span></span>
              <span className="flex w-40 shrink-0 items-center gap-2">{r.status === "running" || r.status === "queued" ? <Progress v={r.progress} active /> : <Badge s={r.status} />}</span>
            </button>))}</div>)}
      </Card>
    </div>
  );
}
