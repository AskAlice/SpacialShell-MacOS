import { getPreferenceValues } from "@raycast/api";
import { execFile } from "node:child_process";
import { accessSync, constants } from "node:fs";
import { homedir } from "node:os";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const candidates = [
  "/Applications/SpacialShell.app/Contents/MacOS/spacialctl",
  `${homedir()}/Applications/SpacialShell.app/Contents/MacOS/spacialctl`,
  "/opt/homebrew/bin/spacialctl",
  "/usr/local/bin/spacialctl",
];

function expandHome(path: string): string {
  if (path === "~") return homedir();
  if (path.startsWith("~/")) return homedir() + path.slice(1);
  return path;
}

function binary(): string {
  const pref = getPreferenceValues<{ spacialctl?: string }>().spacialctl?.trim();
  for (const raw of pref ? [pref, ...candidates] : candidates) {
    const path = expandHome(raw);
    try {
      accessSync(path, constants.X_OK);
      return path;
    } catch {
      // keep looking
    }
  }
  throw new Error("spacialctl not found — set its path in the extension preferences");
}

export async function run(args: string[]): Promise<string> {
  try {
    return (await execFileAsync(binary(), args)).stdout;
  } catch (e) {
    const err = e as { code?: number; stderr?: string; message: string };
    if (err.code === 3) throw new Error("SpacialShell is not running");
    throw new Error(err.stderr?.trim().replace(/^spacialctl: /, "") || err.message);
  }
}

export interface Window {
  id: number;
  pid: number;
  bundleID?: string;
  isFocused: boolean;
  isPlaceholder?: boolean;
  seen?: boolean;
  /** #199: the window's title and its app's name (shells from #198 on). */
  title?: string;
  appName?: string;
}
export interface Workspace {
  id: string;
  name: string;
  /** #198: the title the shell shows for the row ("Web browsing"); older shells send only `name`. */
  title?: string;
  symbol: string;
  layout: string;
  pinned: boolean;
  isActive: boolean;
  windowCount: number;
  windows: Window[];
}
export interface Layout {
  id: string;
  name: string;
  symbol?: string;
  builtin: boolean;
}
export interface Screen {
  display: string;
  isFocused: boolean;
  activeIndex: number;
  workspaces: Workspace[];
}
export interface State {
  v: number;
  capabilities: string[];
  screens: Screen[];
  layouts?: Layout[];
}

export const getState = async (): Promise<State> => JSON.parse(await run(["state"])) as State;
