// The result of the server's `zig-analyzer/health` request and how the status bar and the menu
// show it. Needs no VS Code, so that the unit tests can run it.

export type Level = "ok" | "loading" | "warning" | "error";

export interface HealthProject {
  root: string;
  sub_project: boolean;
  state: "loaded" | "building" | "loading" | "failed" | "not_loaded" | "disabled" | "no_build_zig";
  reason: string | null;
  source_files: number | null;
  last_build: { at_ms: number; files: number; diagnostics: number } | null;
}

export interface HealthResult {
  level: Level;
  summary: string;
  server: { version: string; built_with_zig: string; log_file: string | null };
  zig: {
    path: string | null;
    version: string | null;
    lib_dir: string | null;
    matches_build: boolean | null;
    supported: boolean | null;
    error: string | null;
  };
  projects: HealthProject[];
  problems: { severity: "warning" | "error"; source: string; project: string | null; message: string }[];
  warnings: { at_ms: number; source: string; message: string }[];
  /** Plain text for a bug report */
  report: string;
}

/** The state of the language client */
export type ClientState = "starting" | "running" | "stopped";

export interface BarState {
  /** Text of the status bar item, with its icon */
  text: string;
  tooltip: string;
  /** The background of the item: none for healthy and loading */
  background: "warning" | "error" | undefined;
}

const icons: Record<Level, string> = {
  ok: "$(check)",
  loading: "$(sync~spin)",
  warning: "$(warning)",
  error: "$(error)",
};

/** The level of `health`; a server without the health request reads as healthy */
function levelOf(health: HealthResult | undefined): Level {
  return health?.level ?? "ok";
}

/** The lines below the summary: the zig version and the projects */
export function detailLines(health: HealthResult, shortPath: (p: string) => string = (p) => p): string[] {
  const lines: string[] = [];
  const zig = health.zig;
  if (zig.version) lines.push(`zig ${zig.version}${zig.supported === false ? " (not supported)" : ""}`);
  else if (zig.path) lines.push(`zig: ${shortPath(zig.path)}`);
  for (const p of health.projects) {
    const label = p.state.replace(/_/g, " ");
    lines.push(`${shortPath(p.root)}: ${label}${p.state === "failed" && p.reason ? ` (${p.reason})` : ""}`);
  }
  return lines;
}

/**
 * What the status bar item shows. `health` is undefined when the server does not answer the health
 * request: a running server then reads as healthy, as it did before the request existed.
 */
export function barState(
  state: ClientState,
  health: HealthResult | undefined,
  serverVersion: string | undefined,
  shortPath: (p: string) => string = (p) => p,
): BarState {
  switch (state) {
    case "starting":
      return { text: `${icons.loading} zig-analyzer`, tooltip: "zig-analyzer is starting", background: undefined };
    case "stopped":
      return { text: `${icons.error} zig-analyzer`, tooltip: "zig-analyzer is not running", background: "error" };
    case "running": {
      const version = serverVersion ?? health?.server.version ?? "(unknown version)";
      if (!health) return { text: `${icons.ok} zig-analyzer`, tooltip: `zig-analyzer ${version} is running`, background: undefined };
      const level = levelOf(health);
      const lines = [`zig-analyzer ${version}: ${health.summary}`, ...detailLines(health, shortPath)];
      return {
        text: `${icons[level]} zig-analyzer`,
        tooltip: lines.join("\n"),
        background: level === "error" ? "error" : level === "warning" ? "warning" : undefined,
      };
    }
  }
}

/** The first entry of the menu: the health summary, which opens the status view */
export function menuSummary(health: HealthResult | undefined): { label: string; detail: string | undefined } | undefined {
  if (!health) return undefined;
  const title = { ok: "Healthy", loading: "Loading", warning: "Warning", error: "Error" }[levelOf(health)];
  return { label: `${icons[levelOf(health)]} ${title}: ${health.summary}`, detail: detailLines(health).join(", ") || undefined };
}

/** Whether `err` is the error of a server that does not know the request */
export function isMethodNotFound(err: unknown): boolean {
  return typeof err === "object" && err !== null && (err as { code?: unknown }).code === -32601;
}
