import { commandDocs, modeDoc, topicDocs, type DocTarget } from "./command-docs.ts";
import type { Run } from "./highlight.ts";
import type { MdElement, MdNode, Target } from "./markdown-tree.ts";

/**
 * Turns recognized Flash configuration headers, keys, mapping chords and
 * command references inside highlighted code blocks and inline code spans into
 * links to the corresponding documentation page (or `config.default.toml` line).
 * Plain text stays byte-for-byte identical so syntax rendering and copy buttons
 * never change their output.
 */

const bundledPluginCommands: DocTarget = { page: "commands", anchor: "bundled-plugin-commands" };
const pluginConfig: DocTarget = { page: "plugins", anchor: "enable-and-configure" };
const bindingEntryDoc: DocTarget = { page: "mappings", anchor: "add-replace-or-remove-a-binding" };

const extraCommandDocs: Record<string, DocTarget> = {
  "menu choose": { page: "flashlight", anchor: "pick-from-a-list" },
  "dictate toggle": { page: "dictation" },
  "dictate start": { page: "dictation" },
  "dictate stop": { page: "dictation" },
  "dictate cancel": { page: "dictation" },
  "scratchpad toggle": { page: "tiling" },
};

const extraTopicDocs: Record<string, DocTarget> = {
  dictate: { page: "dictation" },
  menu: { page: "flashlight", anchor: "pick-from-a-list" },
  input: { page: "normal-mode", anchor: "vim-motions-in-text" },
  key: { page: "mappings" },
  tile: { page: "tiling" },
  workspace: { page: "tiling" },
  scratchpad: { page: "tiling" },
  caffeinate: bundledPluginCommands,
  screenshot: bundledPluginCommands,
  snippets: bundledPluginCommands,
  claude: bundledPluginCommands,
  codex: bundledPluginCommands,
  antigravity: bundledPluginCommands,
  grok: bundledPluginCommands,
  ollama: bundledPluginCommands,
  polisher: bundledPluginCommands,
  feed: bundledPluginCommands,
  answers: bundledPluginCommands,
};

const knownModes = new Set([
  "all",
  "normal",
  "insert",
  "command",
  "terminal",
  "hyper",
  "hold",
  "text",
  "visual",
]);

const staticSections: Record<string, DocTarget> = {
  app: { page: "configuration", anchor: "find-the-setting" },
  keyboard: { page: "configuration", anchor: "logical-layout" },
  hints: { page: "hints" },
  overlay: { page: "configuration", anchor: "overlay-appearance" },
  "overlay.dark": { page: "configuration", anchor: "overlay-appearance" },
  mode: { page: "modes" },
  dictation: { page: "dictation" },
  "dictation.replacements": { page: "dictation" },
  flashlight: { page: "flashlight" },
  "flashlight.aliases": { page: "flashlight" },
  "flashlight.precedence": { page: "flashlight" },
  "flashlight.bangs": { page: "flashlight", anchor: "your-own-bangs-and-quicklinks" },
  statusbar: { page: "statusbar" },
  "statusbar.click": { page: "statusbar" },
  "statusbar.modules": { page: "statusbar" },
  widgets: { page: "widgets" },
  monitors: { page: "monitors" },
  popup: { page: "popups" },
  window_rules: { page: "windows" },
  startup: { page: "startup" },
  telemetry: { page: "telemetry" },
  "telemetry.receiver": { page: "telemetry" },
  "telemetry.exporter": { page: "telemetry" },
  plugins: pluginConfig,
  "plugins.tiling": { page: "tiling" },
  "plugins.clipboard": { page: "clipboard" },
  "plugins.calendar": { page: "calendar" },
  "plugins.media": { page: "audio" },
  "plugins.audio": { page: "audio" },
  debug: { page: "troubleshooting" },
};

const userKeySections = new Set([
  "flashlight.bangs",
  "flashlight.aliases",
  "dictation.replacements",
  "statusbar.click",
  "statusbar.modules",
]);

const mappingInlineKeys = new Set(["command", "commands", "label", "repeat"]);

const shellLanguages = new Set(["sh", "bash", "shell", "zsh", "console"]);

const el = (tag: string, attrs: Record<string, string>, children: MdNode[]): MdElement => ({
  tag,
  attrs,
  children,
});

function unquote(text: string): string {
  if (text.length >= 2) {
    const first = text[0];
    if ((first === '"' || first === "'") && text[text.length - 1] === first) {
      return text.slice(1, -1);
    }
  }
  return text;
}

/** Doc target for a known built-in or bundled-plugin command topic. */
export function knownTopicDoc(topic: string): DocTarget | undefined {
  return topicDocs[topic] ?? extraTopicDocs[topic];
}

/** Doc target for a known `<topic> <action>` command, falling back to `<topic>`. */
export function knownCommandDoc(topic: string, action?: string): DocTarget | undefined {
  if (action) {
    const key = `${topic} ${action}`;
    const exact = commandDocs[key] ?? extraCommandDocs[key];
    if (exact) return exact;
  }
  return knownTopicDoc(topic);
}

/** Parses `[table]` or `[[table]]` into the normalized table name, rejecting arrays. */
export function parseTomlSection(raw: string): string | undefined {
  const trimmed = raw.trim();
  const doubled = trimmed.startsWith("[[") && trimmed.endsWith("]]");
  const inner = doubled
    ? trimmed.slice(2, -2).trim()
    : trimmed.startsWith("[") && trimmed.endsWith("]")
      ? trimmed.slice(1, -1).trim()
      : "";
  if (!inner || inner.includes(",") || inner.includes("=")) return undefined;
  return inner.replace(/\s+/g, "");
}

/** Doc target for a normalized Flash TOML table name (`mode.all.mappings`, `popup.btop`, …). */
export function sectionDoc(table: string): DocTarget | undefined {
  const exact = staticSections[table];
  if (exact) return exact;
  if (table.startsWith("mode.layers.")) return { page: "layers" };
  if (table.startsWith("mode.apps.")) {
    return { page: "configuration", anchor: "app-specific-mappings" };
  }
  if (table.startsWith("mode.")) {
    const parts = table.split(".");
    if (
      knownModes.has(parts[1]) &&
      (parts.length === 2 || (parts.length === 3 && parts[2] === "mappings"))
    ) {
      return modeDoc(parts[1]);
    }
    if (parts.length === 2 && parts[1] === "labels") return { page: "modes" };
    return undefined;
  }
  if (table.startsWith("statusbar.sources.")) return { page: "status-plugins" };
  if (table.startsWith("widgets.")) return { page: "widgets" };
  if (table.startsWith("monitors.")) return { page: "monitors" };
  if (table.startsWith("popup.")) return { page: "popups" };
  if (table.startsWith("dictation.")) return { page: "dictation" };
  if (table.startsWith("plugins.") && /^plugins\.[a-z0-9_<>-]+$/i.test(table)) return pluginConfig;
  return undefined;
}

/** Doc target for a mapping LHS key expression (`"cmd+ctrl+["`, `"<leader>z"`, `"g g"`, …). */
export function mappingKeyDoc(rawKey: string): DocTarget {
  const key = unquote(rawKey);
  if (/<leader>/i.test(key)) return { page: "mappings", anchor: "leader-value" };
  if (/\s/.test(key)) return { page: "mappings", anchor: "sequences" };
  if (key.includes("+")) return { page: "mappings", anchor: "modifier-chords" };
  if (/^<?f(?:[1-9]|1\d|20)>?$/i.test(key)) return { page: "mappings", anchor: "function-keys" };
  if (/<[^>]+>/.test(key)) return { page: "mappings", anchor: "named-keys" };
  return { page: "mappings", anchor: "bare-characters" };
}

function configKeyCandidates(section: string, key: string): string[] {
  const out = [`${section}.${key}`];
  if (section.startsWith("popup.")) {
    out.push(`popup.terminal.${key}`, `popup.btop.${key}`, `popup.${key}`);
  } else if (section.startsWith("widgets.")) {
    out.push(`widgets.system.${key}`, `widgets.${key}`);
  } else if (section.startsWith("monitors.")) {
    out.push(
      `monitors.battery.${key}`,
      `monitors.disk.${key}`,
      `monitors.away.${key}`,
      `monitors.standup.${key}`,
      `monitors.${key}`,
    );
  } else if (section.startsWith("statusbar.sources.")) {
    out.push(
      `statusbar.sources.load.${key}`,
      `statusbar.sources.news.${key}`,
      `statusbar.sources.workspace.${key}`,
    );
  } else if (section.startsWith("mode.layers.")) {
    out.push(`mode.layers.resize.${key}`, `mode.layers.tile.${key}`);
  }
  return out;
}

export type ResolveTarget = (target: Target) => string | undefined;

function linkAttrs(href: string, target: Target, className?: string): Record<string, string> {
  const attrs: Record<string, string> = className ? { class: className, href } : { href };
  if (target.kind === "config") {
    attrs.target = "_blank";
    attrs.rel = "noopener noreferrer";
  }
  return attrs;
}

function pageTarget(doc: DocTarget): Target {
  return { kind: "page", path: doc.page, anchor: doc.anchor };
}

function resolveConfigKey(
  section: string,
  key: string,
  resolve: ResolveTarget,
): { target: Target; href: string } | undefined {
  for (const candidate of configKeyCandidates(section, key)) {
    const target: Target = { kind: "config", key: candidate };
    const href = resolve(target);
    if (href) return { target, href };
  }
  return undefined;
}

function plainRunNode(run: Run): MdNode {
  return run.kind ? el("span", { class: `tok-${run.kind}` }, [run.text]) : run.text;
}

function linkTomlRuns(runs: Run[], resolve: ResolveTarget): MdNode[] {
  const out: MdNode[] = [];
  let section: string | undefined;
  let braceDepth = 0;

  // Map string-run indices inside `["flash", "<topic>", "<action>", ...]` to their targets.
  const commandTargets = new Map<number, DocTarget>();
  for (let i = 0; i + 2 < runs.length; i += 1) {
    if (runs[i].kind !== "string" || unquote(runs[i].text) !== "flash") continue;
    if (runs[i + 1].kind || !/^\s*,\s*$/.test(runs[i + 1].text)) continue;
    if (runs[i + 2].kind !== "string") continue;
    const topic = unquote(runs[i + 2].text);
    const topicDoc = knownTopicDoc(topic);
    if (!topicDoc) continue;
    commandTargets.set(i + 2, topicDoc);
    if (
      i + 4 < runs.length &&
      !runs[i + 3].kind &&
      /^\s*,\s*$/.test(runs[i + 3].text) &&
      runs[i + 4].kind === "string"
    ) {
      const action = unquote(runs[i + 4].text);
      if (/^[a-z][a-z0-9_-]*$/.test(action)) {
        const actionDoc = knownCommandDoc(topic, action);
        if (actionDoc) commandTargets.set(i + 4, actionDoc);
      }
    }
  }

  for (let i = 0; i < runs.length; i += 1) {
    const run = runs[i];
    if (!run.kind) {
      for (const ch of run.text) {
        if (ch === "{") braceDepth += 1;
        else if (ch === "}" && braceDepth > 0) braceDepth -= 1;
      }
      out.push(run.text);
      continue;
    }

    if (run.kind === "section") {
      const parsed = parseTomlSection(run.text);
      if (parsed !== undefined) {
        braceDepth = 0;
        const doc = sectionDoc(parsed);
        section = doc ? parsed : undefined;
        if (doc) {
          const target = pageTarget(doc);
          const href = resolve(target);
          if (href) {
            const lead = /^[ \t]*/.exec(run.text)![0];
            if (lead) out.push(lead);
            out.push(
              el("a", linkAttrs(href, target, "tok-section"), [run.text.slice(lead.length)]),
            );
            continue;
          }
        }
      }
      out.push(plainRunNode(run));
      continue;
    }

    if (run.kind === "key") {
      const key = unquote(run.text);
      if (section?.endsWith(".mappings")) {
        const doc =
          braceDepth === 0
            ? mappingKeyDoc(run.text)
            : mappingInlineKeys.has(key)
              ? bindingEntryDoc
              : undefined;
        if (doc) {
          const target = pageTarget(doc);
          const href = resolve(target);
          if (href) {
            out.push(el("a", linkAttrs(href, target, "tok-key"), [run.text]));
            continue;
          }
        }
      } else if (section && !userKeySections.has(section) && braceDepth === 0) {
        const hit = resolveConfigKey(section, key, resolve);
        if (hit) {
          out.push(el("a", linkAttrs(hit.href, hit.target, "tok-key"), [run.text]));
          continue;
        }
      } else if (!section && key.includes(".")) {
        const target: Target = { kind: "config", key };
        const href = resolve(target);
        if (href) {
          out.push(el("a", linkAttrs(href, target, "tok-key"), [run.text]));
          continue;
        }
      }
      out.push(plainRunNode(run));
      continue;
    }

    if (run.kind === "string") {
      const doc = commandTargets.get(i);
      if (doc) {
        const target = pageTarget(doc);
        const href = resolve(target);
        if (href) {
          out.push(el("a", linkAttrs(href, target, "tok-string"), [run.text]));
          continue;
        }
      }
    }

    out.push(plainRunNode(run));
  }
  return out;
}

const shellCommandPattern =
  /(^|[\s;|&(])(flash)([ \t]+)([a-z][a-z0-9_-]*)(?:([ \t]+)([a-z][a-z0-9_-]*))?/g;

function linkShellRuns(runs: Run[], resolve: ResolveTarget): MdNode[] {
  const out: MdNode[] = [];
  for (const run of runs) {
    if (run.kind) {
      out.push(plainRunNode(run));
      continue;
    }
    const text = run.text;
    let last = 0;
    shellCommandPattern.lastIndex = 0;
    for (const match of text.matchAll(shellCommandPattern)) {
      const index = match.index ?? 0;
      const [, prefix, exe, space1, topic, space2, action] = match;
      const topicDoc = knownTopicDoc(topic);
      if (!topicDoc) continue;
      const topicTarget = pageTarget(topicDoc);
      const topicHref = resolve(topicTarget);
      const actionDoc = action ? knownCommandDoc(topic, action) : undefined;
      const actionTarget = actionDoc ? pageTarget(actionDoc) : undefined;
      const actionHref = actionTarget ? resolve(actionTarget) : undefined;
      if (!topicHref && !actionHref) continue;
      const before = text.slice(last, index) + prefix + exe + space1;
      if (before) out.push(before);
      out.push(topicHref ? el("a", linkAttrs(topicHref, topicTarget), [topic]) : topic);
      if (action) {
        out.push(space2);
        out.push(actionHref ? el("a", linkAttrs(actionHref, actionTarget!), [action]) : action);
      }
      last = index + match[0].length;
    }
    if (last < text.length) out.push(text.slice(last));
  }
  return out;
}

/** Converts highlighted fenced-code runs into `MdNode`s with doc links where relevant. */
export function linkCodeRuns(
  runs: Run[],
  language: string | undefined,
  resolve: ResolveTarget,
): MdNode[] {
  if (language === "toml") return linkTomlRuns(runs, resolve);
  if (language && shellLanguages.has(language)) return linkShellRuns(runs, resolve);
  return runs.map(plainRunNode);
}

/** Resolves an unlinked inline `<code>` span in the manual to its doc link, if any. */
export function resolveInlineCodeLink(
  text: string,
  resolve: ResolveTarget,
): { target: Target; href: string } | undefined {
  const trimmed = text.trim();
  if (!trimmed || trimmed !== text) return undefined;

  // `[section]` or `[[section]]`
  if (trimmed.startsWith("[") && trimmed.endsWith("]")) {
    const parsed = parseTomlSection(trimmed);
    const doc = parsed ? sectionDoc(parsed) : undefined;
    if (doc) {
      const target = pageTarget(doc);
      const href = resolve(target);
      if (href) return { target, href };
    }
    return undefined;
  }

  // `[section] key`
  const sectionKey = /^(\[\[?[^\]\n]+\]\]?)\s+([a-z][a-z0-9_-]*)$/.exec(trimmed);
  if (sectionKey) {
    const parsed = parseTomlSection(sectionKey[1]);
    if (parsed && sectionDoc(parsed)) {
      const hit = resolveConfigKey(parsed, sectionKey[2], resolve);
      if (hit) return hit;
    }
    return undefined;
  }

  // Exact dotted `config.default.toml` key (`hints.ocr_fallback`, `mode.normal.leader`, …)
  if (/^[a-z][a-z0-9_-]*(?:\.[a-z0-9_-]+)+$/.test(trimmed)) {
    const target: Target = { kind: "config", key: trimmed };
    const href = resolve(target);
    if (href) return { target, href };
    return undefined;
  }

  // `flash <topic> [<action>...]` or `:<topic> [<action>...]`
  const cli = /^(?:flash\s+|:)([a-z][a-z0-9_-]*)(?:\s+([a-z][a-z0-9_-]*))?(?:\s|$)/.exec(trimmed);
  if (cli) {
    const doc = knownCommandDoc(cli[1], cli[2]);
    if (doc) {
      const target = pageTarget(doc);
      const href = resolve(target);
      if (href) return { target, href };
    }
    return undefined;
  }

  // Exact two-word dedicated command (`mode normal`, `mouse grid`, `window move`, …)
  const exact = commandDocs[trimmed] ?? extraCommandDocs[trimmed];
  if (exact) {
    const target = pageTarget(exact);
    const href = resolve(target);
    if (href) return { target, href };
  }

  return undefined;
}

/** Every static doc target in this module, so `docs.test.ts` checks them against real headings. */
export function allCodeDocTargets(): [string, DocTarget][] {
  return [
    ...Object.entries(extraCommandDocs),
    ...Object.entries(extraTopicDocs),
    ...Object.entries(staticSections),
    ["mapping entry", bindingEntryDoc],
    ["mapping leader", mappingKeyDoc("<leader>z")],
    ["mapping sequence", mappingKeyDoc("g g")],
    ["mapping chord", mappingKeyDoc("cmd+ctrl+[")],
    ["mapping function", mappingKeyDoc("f12")],
    ["mapping named", mappingKeyDoc("<space>")],
    ["mapping bare", mappingKeyDoc("f")],
    ["section layers", sectionDoc("mode.layers.resize")!],
    ["section apps", sectionDoc('mode.apps."com.apple.Safari".normal.mappings')!],
    ["section statusbar sources", sectionDoc("statusbar.sources.load")!],
  ];
}
