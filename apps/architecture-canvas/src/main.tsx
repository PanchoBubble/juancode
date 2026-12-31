// The Architecture tab's page: one model.c4, one view at a time. Boxes can be moved
// (juancode-mwep.3); the model itself is only edited in its files, and shown as they change.
import type { LayoutType } from "likec4/core/types";
import { createLikeC4Model } from "likec4/model";
import {
  CompoundActions,
  CompoundNodeContainer,
  CompoundTitle,
  createLikeC4Editor,
  DefaultHandles,
  ElementActions,
  ElementData,
  ElementNodeContainer,
  ElementShape,
  LikeC4EditorProvider,
  LikeC4ModelProvider,
  NodeDrifts,
  ReactLikeC4,
  compoundElementNode,
  elementNode,
  useDiagramCompareLayout,
} from "likec4/react";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import "./style.css";

interface Opened {
  data?: unknown;
  errors?: { file: string; line: number; message: string }[];
  /** Why the sidecar would not open it at all, or could not save a move. */
  error?: string;
}

/** The app's web view host (DesignCanvasHost.swift); absent in a browser. */
const host = window as unknown as {
  webkit?: { messageHandlers: { designCanvas?: { postMessage(m: object): void } } };
  designCanvas?: { show(view: string): void };
};
const tell = (m: object) => host.webkit?.messageHandlers.designCanvas?.postMessage(m);

const path = new URLSearchParams(location.search).get("path") ?? "";
const query = `?path=${encodeURIComponent(path)}`;

// LikeC4's own nodes minus their toolbar, whose colour and shape pickers edit the source.
const renderNodes = {
  element: elementNode(({ nodeProps }) => (
    <ElementNodeContainer nodeProps={nodeProps}>
      <NodeDrifts nodeProps={nodeProps} />
      <ElementShape {...nodeProps} />
      <ElementData {...nodeProps} />
      <ElementActions {...nodeProps} />
      <DefaultHandles direction={nodeProps.data.viewLayoutDir} />
    </ElementNodeContainer>
  )),
  compoundElement: compoundElementNode(({ nodeProps }) => (
    <CompoundNodeContainer nodeProps={nodeProps}>
      <NodeDrifts nodeProps={nodeProps} />
      <CompoundTitle {...nodeProps} />
      <CompoundActions {...nodeProps} />
      <DefaultHandles direction={nodeProps.data.viewLayoutDir} />
    </CompoundNodeContainer>
  )),
};

// Backspace would drop the selected box from the saved view; deleting is not offered.
// Passed through to React Flow, though LikeC4's type leaves it out.
const noDeleteKey = { deleteKeyCode: null } as object;

/** An arranged view does not take in new boxes by itself. This adds them and keeps the rest. */
function NewBoxes({ count }: { count: number }) {
  const [state, { applyLatestToManual }] = useDiagramCompareLayout();
  if (!count || !state.canApplyLatest) return null;
  return (
    // Inline: the diagram is in a shadow root, out of style.css's reach.
    <button
      onClick={applyLatestToManual}
      style={{
        position: "absolute",
        top: 8,
        right: 8,
        zIndex: 10,
        font: "13px system-ui, sans-serif",
        color: "#1e1e1e",
        background: "#f0a648",
        border: 0,
        borderRadius: 5,
        padding: "4px 10px",
        cursor: "pointer",
      }}
    >
      {count} new {count === 1 ? "box" : "boxes"} · add
    </button>
  );
}

function Diagram({
  data,
  editable,
  onSaved,
}: {
  data: unknown;
  editable: boolean;
  onSaved: (error?: string) => void;
}) {
  const model = useMemo(() => createLikeC4Model(data), [data]);
  const latest = useRef(model);
  latest.current = model;
  const ids = [...model.views()].map((v) => String(v.id));
  const [picked, setTrail] = useState<string[]>(() => {
    const home = ids.includes("index") ? "index" : ids[0]!;
    const asked = new URLSearchParams(location.search).get("frame") ?? "";
    return asked !== home && ids.includes(asked) ? [home, asked] : [home];
  });
  const [layouts, setLayouts] = useState<Record<string, LayoutType>>({});
  // A view can be renamed or removed on disk while it is open.
  const known = picked.filter((id) => ids.includes(id));
  const trail = known.length ? known : [ids.includes("index") ? "index" : ids[0]!];
  const viewId = trail[trail.length - 1]!;
  const view = model.findView(viewId)!;
  const layoutType = layouts[viewId] ?? "manual";
  const arranged = view.$layouted;
  const added =
    layoutType === "manual" && arranged._layout === "manual"
      ? view.$view.nodes.filter((n) => !arranged.nodes.some((m) => m.id === n.id)).length
      : 0;
  const title = (id: string) => model.findView(id)?.title ?? id;
  // Going to a level already on the trail goes back to it.
  const open = (id: string) =>
    setTrail(trail.includes(id) ? trail.slice(0, trail.indexOf(id) + 1) : [...trail, id]);
  // The app's view list picks a level here, and follows the levels opened here. Set on every
  // render, so a pick after a live refresh sees the latest model.
  useEffect(() => {
    host.designCanvas = { show: (view) => model.findView(view) && open(view) };
  });
  useEffect(() => tell({ ready: true }), []);
  useEffect(() => void tell({ view: viewId }), [viewId]);
  const editor = useMemo(
    () =>
      createLikeC4Editor({
        fetchView: (id, layout) => {
          const found = latest.current.findView(id)!;
          return layout === "auto" ? found.$view : found.$layouted;
        },
        handleChange: async (id, change) => {
          try {
            const res = await fetch("/api/architecture/layout", {
              method: "POST",
              headers: { "content-type": "application/json" },
              body: JSON.stringify({ path, viewId: id, change }),
            });
            if (!res.ok) throw new Error(((await res.json()) as Opened).error);
            onSaved();
          } catch (e) {
            onSaved(`The move was not saved: ${e instanceof Error ? e.message : String(e)}`);
            throw e;
          }
        },
      }),
    [onSaved],
  );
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
          <LikeC4EditorProvider editor={editable ? editor : null}>
            <ReactLikeC4
              key={viewId} // a fresh mount fits the level to the panel
              viewId={viewId}
              layoutType={layoutType}
              onLayoutTypeChange={(type) => setLayouts({ ...layouts, [viewId]: type })}
              renderNodes={renderNodes}
              reactFlowProps={noDeleteKey}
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
            >
              <NewBoxes count={added} />
            </ReactLikeC4>
          </LikeC4EditorProvider>
        </LikeC4ModelProvider>
      </main>
    </>
  );
}

function Problems({ opened }: { opened: Opened }) {
  return (
    <>
      {opened.error && <pre>{opened.error}</pre>}
      {opened.errors?.map((e, i) => (
        <pre key={i}>
          {e.file}:{e.line} {e.message}
        </pre>
      ))}
    </>
  );
}

function Page() {
  const [opened, setOpened] = useState<Opened>();
  const [unsaved, setUnsaved] = useState<string>();
  const asked = useRef(0);
  const body = useRef("");
  const load = useCallback(() => {
    const mine = ++asked.current;
    fetch(`/api/architecture/model${query}`)
      .then((r) => r.text())
      .then((text) => {
        if (mine !== asked.current || text === body.current) return;
        body.current = text;
        const next = JSON.parse(text) as Opened;
        // A refused or broken folder keeps the picture already drawn.
        setOpened((before) => ({ ...next, data: next.data ?? before?.data }));
      })
      .catch((e: unknown) => {
        if (mine !== asked.current) return;
        body.current = "";
        setOpened((before) => ({ error: String(e), data: before?.data }));
      });
  }, []);
  useEffect(() => {
    load();
    const events = new EventSource(`/api/architecture/events${query}`);
    events.onopen = load; // also after a sidecar restart
    events.onmessage = load;
    return () => events.close();
  }, [load]);
  const saved = useCallback(
    (error?: string) => {
      setUnsaved(error);
      load();
    },
    [load],
  );
  if (!opened) return <p>Laying out the diagram…</p>;
  const broken = !!(opened.error || opened.errors?.length);
  if (!opened.data)
    return (
      <section role="alert">
        <h1>This model cannot be shown</h1>
        <Problems opened={opened} />
      </section>
    );
  return (
    <>
      {(broken || unsaved) && (
        <aside role="alert">
          {broken && <h1>Showing the last version that could be read</h1>}
          <Problems opened={opened} />
          {unsaved && <pre>{unsaved}</pre>}
        </aside>
      )}
      <Diagram data={opened.data} editable={!broken} onSaved={saved} />
    </>
  );
}

// LikeC4 starts every diagram locked, and the button that unlocks it is in the controls we do not
// show. It reads this as a diagram starts; toggling once it runs was dropped.
sessionStorage.setItem("likec4:diagram:toggledFeatures", JSON.stringify({ enableReadOnly: false }));

createRoot(document.getElementById("root")!).render(<Page />);
