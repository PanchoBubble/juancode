// The Architecture tab's page (juancode-mwep.2): one model.c4, one view at a time, view only.
import { createLikeC4Model } from "likec4/model";
import { LikeC4ModelProvider, ReactLikeC4 } from "likec4/react";
import { useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import "./style.css";

interface Opened {
  data?: unknown;
  errors?: { file: string; line: number; message: string }[];
  /** Why the sidecar would not open it at all. */
  error?: string;
}

function Diagram({ data }: { data: unknown }) {
  const [model] = useState(() => createLikeC4Model(data));
  const [trail, setTrail] = useState(() => {
    const ids = [...model.views()].map((v) => String(v.id));
    return [ids.includes("index") ? "index" : ids[0]!];
  });
  const viewId = trail[trail.length - 1]!;
  const title = (id: string) => model.findView(id)?.title ?? id;
  // Going to a level already on the trail goes back to it.
  const open = (id: string) =>
    setTrail((t) => (t.includes(id) ? t.slice(0, t.indexOf(id) + 1) : [...t, id]));
  return (
    <>
      <nav aria-label="Levels">
        <button disabled={trail.length < 2} onClick={() => setTrail(trail.slice(0, -1))}>
          ‹ Back
        </button>
        {trail.map((id) => (
          <button
            key={id}
            aria-current={id === viewId ? "page" : undefined}
            onClick={() => open(id)}
          >
            {title(id)}
          </button>
        ))}
      </nav>
      <main>
        <LikeC4ModelProvider likec4model={model}>
          <ReactLikeC4
            key={viewId} // a fresh mount fits the level to the panel
            viewId={viewId}
            fitView
            controls={false}
            colorScheme="dark"
            injectFontCss={false} // it loads fonts from a CDN
            background="dots"
            pannable
            zoomable
            showNavigationButtons={false}
            onNavigateTo={(to) => open(String(to))}
            onNodeClick={(node) => node.navigateTo && open(String(node.navigateTo))}
          />
        </LikeC4ModelProvider>
      </main>
    </>
  );
}

function Page() {
  const [opened, setOpened] = useState<Opened>();
  useEffect(() => {
    const path = new URLSearchParams(location.search).get("path") ?? "";
    fetch(`/api/architecture/model?path=${encodeURIComponent(path)}`)
      .then((r) => r.json() as Promise<Opened>)
      .then(setOpened, (e: unknown) => setOpened({ error: String(e) }));
  }, []);
  if (!opened) return <p>Laying out the diagram…</p>;
  if (opened.data) return <Diagram data={opened.data} />;
  return (
    <section role="alert">
      <h1>This model cannot be shown</h1>
      {opened.error && <pre>{opened.error}</pre>}
      {opened.errors?.map((e, i) => (
        <pre key={i}>
          {e.file}:{e.line} {e.message}
        </pre>
      ))}
    </section>
  );
}

createRoot(document.getElementById("root")!).render(<Page />);
