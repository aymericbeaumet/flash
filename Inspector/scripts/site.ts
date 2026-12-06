// Builds the manual from `docs/` for the resident and for the published site.
//
//   node scripts/site.ts check            every link of every page, both sites
//   node scripts/site.ts bundle <dir> [--revision=<commit>]
//                                         docs.json, search.json, routes.json and files/ for the app bundle
//   node scripts/site.ts site <dir>       the published site, prerendered page by page, with its
//                                         navigation and its search as hashed files under _app/
//
// Every command fails on a broken link or anchor, a page missing from
// docs/nav.json or a navigation entry without its file: the parity of the
// strict documentation build this replaces. `site` also renders every page
// for both sites and checks each link the HTML carries.

import { createHash } from "node:crypto";
import { realpathSync } from "node:fs";
import { copyFile, mkdir, mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import {
  docsIndex,
  livePageNames,
  siteLinks,
  type DocsBundle,
  type ManualPage,
  type NavNode,
  type SiteLinks,
  type SiteMode,
} from "../src/lib/docsite.ts";
import { decodeEntities, parseFrontmatter, type Frontmatter } from "../src/lib/markdown.ts";
import { trailRoute } from "../src/lib/shell.ts";
import { splitSections, type SiteIndex } from "../src/site/assets.ts";
import { speculationRules } from "../src/site/navigation.ts";
import { searchSections, type Problem } from "./docs-bundle.ts";
import { docsDirectory, loadDocs } from "./docs-source.ts";

const inspector = join(dirname(fileURLToPath(import.meta.url)), "..");
/**
 * The card a shared link shows: `docs/assets/social-card.jpg`, 1280 by 640
 * (`mise run build:social-card`), published at the site's root.
 */
const socialCard = "social-card.jpg";
const socialCardAlt =
  "Flash for macOS — keyboard hints, Vim mode, window tiling, and local voice dictation";
const homeTitle = "Flash for macOS — Keyboard Hints, Vim Mode, Tiling & Local Dictation";
const alternativesIndexTitle = "macOS Alternatives Compared — Flash vs 100+ Tools";
export const homeDescription =
  "Flash is a free, open-source macOS keyboard utility uniting Accessibility hints, Vim text mode, window tiling, a launcher, status bar, and local voice dictation.";
const searchDescription =
  "Search the Flash macOS documentation for keyboard hints, Vim modes, tiling, plugins, configuration keys, commands, and alternatives.";
const notFoundDescription =
  "This address is not part of the Flash documentation. Return to the overview or search the manual.";

function fail(problems: Problem[]): never {
  console.error(
    `The documentation has ${problems.length} ${problems.length === 1 ? "problem" : "problems"}:`,
  );
  for (const problem of problems) console.error(`  docs/${problem.file}: ${problem.message}`);
  process.exit(1);
}

async function write(path: string, data: string | Uint8Array) {
  await mkdir(dirname(path), { recursive: true });
  await writeFile(path, data);
}

async function copyFiles(bundle: DocsBundle, out: string) {
  for (const file of bundle.files) {
    await mkdir(dirname(join(out, file)), { recursive: true });
    await copyFile(join(docsDirectory, file), join(out, file));
  }
}

/**
 * The resident's copy: the manual (its repository links pinned to the commit
 * it was built from), its search sections, the names it routes for `:help`
 * completion (`HelpDocs.manualNames`) and its other files.
 */
async function writeBundle(bundle: DocsBundle, out: string, revision?: string) {
  await rm(out, { recursive: true, force: true });
  await write(join(out, "docs.json"), JSON.stringify(revision ? { ...bundle, revision } : bundle));
  await write(join(out, "search.json"), JSON.stringify(searchSections(bundle)));
  await write(
    join(out, "routes.json"),
    JSON.stringify({
      pages: bundle.pages.map((page) => ({ path: page.path, aliases: page.aliases })),
    }),
  );
  await copyFiles(bundle, join(out, "files"));
}

/** A published alias (`/flash/config/`) is a stub that moves to its page, with or without JavaScript. */
function aliasStub(title: string, target: string, canonical: string): string {
  const url = escapeHTML(target);
  return `<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <title>${escapeHTML(title)}</title>
    <link rel="canonical" href="${escapeHTML(canonical)}" />
    <meta name="robots" content="noindex" />
    <meta http-equiv="refresh" content="0; url=${url}" />
    <script>location.replace(${scriptJSON(target)} + location.hash);</script>
  </head>
  <body><p><a href="${url}">${escapeHTML(title)}</a></p></body>
</html>
`;
}

const escapeHTML = (text: string) =>
  text.replace(/[&<>"']/g, (character) => `&#${character.charCodeAt(0)};`);
/** JSON inside a script element: no `</script>` or comment opener can end it. */
const scriptJSON = (value: unknown) =>
  JSON.stringify(value)
    .replace(/</g, "\\u003c")
    .replace(/\u2028/g, "\\u2028")
    .replace(/\u2029/g, "\\u2029");

const blockCloseTags = new Set([
  "p",
  "div",
  "li",
  "h1",
  "h2",
  "h3",
  "h4",
  "h5",
  "h6",
  "tr",
  "dt",
  "dd",
  "blockquote",
]);

function plainText(html: string): string {
  let out = "";
  let i = 0;
  while (i < html.length) {
    if (html[i] === "<") {
      const end = html.indexOf(">", i + 1);
      if (end < 0) break;
      const raw = html.slice(i + 1, end).trim();
      const closing = raw.startsWith("/");
      const name = (closing ? raw.slice(1) : raw).split(/[\s/]/, 1)[0].toLowerCase();
      if ((!closing && name === "br") || (closing && blockCloseTags.has(name))) out += " ";
      i = end + 1;
      continue;
    }
    out += html[i];
    i += 1;
  }
  return decodeEntities(out).replace(/\s+/g, " ").trim();
}

/** Truncates prose at a sentence or word boundary to at most `max` characters. */
export function truncateDescription(text: string, max = 158): string {
  const collapsed = text.replace(/\s+/g, " ").trim();
  if (collapsed.length <= max) return collapsed;
  const window = collapsed.slice(0, max + 1);
  let sentenceEnd = -1;
  for (const match of window.matchAll(/[.!?]["”’)]?(?=\s)/g)) {
    const end = match.index + match[0].length;
    if (end <= max) sentenceEnd = end;
  }
  if (sentenceEnd >= Math.floor(max * 0.45)) return collapsed.slice(0, sentenceEnd);
  const budget = max - 1;
  const slice = collapsed.slice(0, budget + 1);
  const space = slice.lastIndexOf(" ");
  const head = (space > 0 ? slice.slice(0, space) : collapsed.slice(0, budget)).replace(
    /[,;:—–(\s-]+$/,
    "",
  );
  return `${head}…`;
}

/** Extracts a concise snippet from a rendered article's leading `Quick verdict:` quote or first prose paragraph. */
export function extractDescription(articleHtml: string, max = 158): string | undefined {
  const marker = '<div class="article-body">';
  const start = articleHtml.indexOf(marker);
  const body = start >= 0 ? articleHtml.slice(start + marker.length) : articleHtml;
  const footer = body.indexOf('<footer class="article-footer"');
  const scope = (footer >= 0 ? body.slice(0, footer) : body).trimStart();
  const quote = /^<blockquote\b[^>]*>([\s\S]*?)<\/blockquote>/i.exec(scope);
  if (quote) {
    const text = plainText(quote[1]);
    if (/^quick verdict:/i.test(text)) return truncateDescription(text, max);
  }
  const firstParagraph = (html: string) => {
    for (const match of html.matchAll(/<p(?:\s+([^>]*))?>([\s\S]*?)<\/p>/gi)) {
      const attrs = match[1] ?? "";
      if (/\bclass="[^"]*\b(?:admonition-title|eyebrow)\b/.test(attrs)) continue;
      const text = plainText(match[2]);
      if (text) return truncateDescription(text, max);
    }
    return undefined;
  };
  const withoutBlocks = scope
    .replace(/<pre\b[\s\S]*?<\/pre>/gi, "")
    .replace(/<table\b[\s\S]*?<\/table>/gi, "")
    .replace(/<blockquote\b[\s\S]*?<\/blockquote>/gi, "");
  return firstParagraph(withoutBlocks) ?? firstParagraph(scope);
}

/** Search-intent document `<title>` for a manual page (leaves `<h1>` and `PageEntry.title` untouched). */
export function pageTitle(
  entry: Pick<ManualPage, "path" | "title" | "heading">,
  siteName: string,
  frontmatter: Frontmatter = {},
): string {
  if (frontmatter.title) return frontmatter.title;
  if (entry.path === "") return homeTitle;
  if (entry.path === "alternatives") return alternativesIndexTitle;
  if (entry.path.startsWith("alternatives/")) {
    const tool = entry.title;
    return `${tool} Alternative for macOS — ${siteName} vs ${tool}`;
  }
  const base = entry.heading ?? entry.title;
  if (
    base === siteName ||
    (base.length > siteName.length &&
      base.endsWith(siteName) &&
      /[\s·—-]/.test(base[base.length - siteName.length - 1]))
  ) {
    return base;
  }
  return `${base} · ${siteName}`;
}

/** Extracts `**Question?** Answer` pairs under `## FAQ` from rendered article HTML. */
export function extractFAQ(articleHtml: string): { question: string; answer: string }[] {
  const heading = /<h2\b[^>]*\bid="faq"[^>]*>[\s\S]*?<\/h2>/i.exec(articleHtml);
  if (!heading) return [];
  const after = articleHtml.slice(heading.index + heading[0].length);
  const end = after.search(/<(?:h2|footer)\b|<\/article>/i);
  const section = end >= 0 ? after.slice(0, end) : after;
  const pairs: { question: string; answer: string }[] = [];
  for (const match of section.matchAll(
    /<p(?:\s+[^>]*)?>\s*<strong>([\s\S]*?)<\/strong>([\s\S]*?)<\/p>/gi,
  )) {
    const question = plainText(match[1]);
    const answer = plainText(match[2]);
    if (question.endsWith("?") && answer) pairs.push({ question, answer });
  }
  return pairs;
}

/** Compact JSON-LD structured data for a published manual page. */
export function pageJsonLD(
  bundle: DocsBundle,
  links: SiteLinks,
  entry: ManualPage,
  description: string,
  articleHtml?: string,
): Record<string, unknown> | undefined {
  if (entry.path === "") {
    const repository = bundle.site.repository?.replace(/\/$/, "");
    return {
      "@context": "https://schema.org",
      "@graph": [
        {
          "@type": "SoftwareApplication",
          name: bundle.site.name,
          operatingSystem: "macOS 13+",
          applicationCategory: "UtilitiesApplication",
          url: bundle.site.url,
          ...(repository
            ? { codeRepository: repository, downloadUrl: `${repository}/releases` }
            : {}),
          offers: { "@type": "Offer", price: "0", priceCurrency: "USD" },
          description,
        },
        {
          "@type": "WebSite",
          name: bundle.site.name,
          url: bundle.site.url,
          potentialAction: {
            "@type": "SearchAction",
            target: `${bundle.site.url}search/?q={search_term_string}`,
            "query-input": "required name=search_term_string",
          },
        },
      ],
    };
  }
  if (!entry.listed) return undefined;
  const items: { "@type": "ListItem"; position: number; name: string; item: string }[] = [
    { "@type": "ListItem", position: 1, name: bundle.site.name, item: bundle.site.url },
  ];
  const seen = new Set<string>([""]);
  for (let depth = 0; depth < entry.trail.length; depth += 1) {
    const target = trailRoute(bundle, entry.trail, depth);
    if (target === undefined || target === entry.path || seen.has(target)) continue;
    seen.add(target);
    items.push({
      "@type": "ListItem",
      position: items.length + 1,
      name: entry.trail[depth],
      item: new URL(links.page(target), bundle.site.url).href,
    });
  }
  items.push({
    "@type": "ListItem",
    position: items.length + 1,
    name: entry.heading ?? entry.title,
    item: new URL(links.page(entry.path), bundle.site.url).href,
  });
  const breadcrumb = { "@type": "BreadcrumbList", itemListElement: items };
  if (entry.path === "comparison" && articleHtml) {
    const faq = extractFAQ(articleHtml);
    if (faq.length) {
      return {
        "@context": "https://schema.org",
        "@graph": [
          breadcrumb,
          {
            "@type": "FAQPage",
            mainEntity: faq.map(({ question, answer }) => ({
              "@type": "Question",
              name: question,
              acceptedAnswer: { "@type": "Answer", text: answer },
            })),
          },
        ],
      };
    }
  }
  return { "@context": "https://schema.org", ...breadcrumb };
}

/** Deterministic Markdown index (`llms.txt`) ordered from `bundle.nav`. */
export function buildLlmsTxt(
  bundle: DocsBundle,
  links: SiteLinks,
  descriptions: ReadonlyMap<string, string>,
): string {
  const byPath = new Map(bundle.pages.map((entry) => [entry.path, entry]));
  const lines: string[] = [
    `# ${bundle.site.name}`,
    "",
    `> ${descriptions.get("") ?? homeDescription}`,
    "",
    `Canonical URL: ${bundle.site.url}`,
  ];
  if (bundle.site.repository) lines.push(`Repository: ${bundle.site.repository}`);
  const bullet = (title: string, path: string) => {
    const url = new URL(links.page(path), bundle.site.url).href;
    const summary = descriptions.get(path);
    const label = title.replace(/[\[\]\r\n]/g, " ").trim();
    return summary ? `- [${label}](${url}): ${summary}` : `- [${label}](${url})`;
  };
  const emitSubgroup = (group: NavNode, prefix: string[]) => {
    const direct: NavNode[] = [];
    const nested: NavNode[] = [];
    for (const child of group.items ?? []) {
      if (child.items) nested.push(child);
      else if (child.path !== undefined && byPath.get(child.path)?.listed) direct.push(child);
    }
    const heading = [...prefix, group.title].join(" — ");
    if (direct.length) {
      lines.push("", `### ${heading}`, "");
      for (const item of direct) lines.push(bullet(item.title, item.path!));
    }
    for (const sub of nested) emitSubgroup(sub, [...prefix, group.title]);
  };
  const topPages: NavNode[] = [];
  for (const node of bundle.nav) {
    if (node.items) {
      if (topPages.length) {
        lines.push("", "## Overview", "");
        for (const item of topPages.splice(0)) lines.push(bullet(item.title, item.path!));
      }
      lines.push("", `## ${node.title}`);
      const direct: NavNode[] = [];
      const nested: NavNode[] = [];
      for (const child of node.items) {
        if (child.items) nested.push(child);
        else if (child.path !== undefined && byPath.get(child.path)?.listed) direct.push(child);
      }
      if (direct.length) {
        lines.push("");
        for (const item of direct) lines.push(bullet(item.title, item.path!));
      }
      for (const sub of nested) emitSubgroup(sub, []);
    } else if (node.path !== undefined && byPath.get(node.path)?.listed) {
      topPages.push(node);
    }
  }
  if (topPages.length) {
    lines.push("", "## Pages", "");
    for (const item of topPages) lines.push(bullet(item.title, item.path!));
  }
  lines.push("");
  return lines.join("\n");
}

type Renderer = (
  mode: SiteMode,
  bundle: DocsBundle,
  path: string,
) => { head: string; body: string; article?: string };

/** A name that changes with the content, so the file caches for good. */
const hashed = (name: string, extension: string, content: string) =>
  `${name}-${createHash("sha256").update(content).digest("base64url").slice(0, 8)}.${extension}`;

/** The reading area the site's app renders empty, for the page's article. */
const readingArea = /(<div class="reading-area[^"]*">)(<\/div>)/g;
/** What a server render leaves for a hydration to find its place by. */
const hydrationMarkers = /<!--[^>]*-->/g;

/**
 * The HTML without them. Taking one marker out can join the halves of
 * another (`<!-<!--[-->-->`), so this repeats until none is left.
 */
function withoutHydrationMarkers(html: string): string {
  let previous: string;
  do {
    previous = html;
    html = html.replace(hydrationMarkers, "");
  } while (html !== previous);
  return html;
}

/** The published pages' links all lead somewhere on the site, and nowhere local. */
function checkPublished(
  pages: Map<string, string>,
  assets: Set<string>,
  root: string,
  siteURL: string,
): string[] {
  const problems: string[] = [];
  const ids = new Map<string, Set<string>>();
  const idsOf = (file: string) => {
    let found = ids.get(file);
    if (!found) {
      found = new Set(
        [...(pages.get(file) ?? "").matchAll(/\sid="([^"]+)"/g)].map((match) => match[1]),
      );
      ids.set(file, found);
    }
    return found;
  };
  for (const [file, html] of pages) {
    const base = new URL(`${root}/${file.replace(/index\.html$/, "")}`, siteURL);
    for (const match of html.matchAll(/<(a|link|script|img)\b[^>]*?\s(href|src)="([^"]*)"/g)) {
      const raw = match[3].replace(/&amp;/g, "&");
      const where = `${file}: ${match[2]}="${raw}"`;
      if (/localhost|127\.0\.0\.1|\[::1\]/i.test(raw)) {
        problems.push(`${where} points at this Mac`);
        continue;
      }
      if (/^[a-z][a-z\d+.-]*:/i.test(raw)) {
        // The canonical link is the one absolute spelling of a page.
        if (raw.startsWith(siteURL) && !match[0].includes('rel="canonical"'))
          problems.push(`${where} spells an internal link as a URL`);
        continue;
      }
      const url = new URL(raw, base);
      if (!url.pathname.startsWith(`${root}/`)) {
        problems.push(`${where} leaves the site (${url.pathname})`);
        continue;
      }
      let target = decodeURIComponent(url.pathname.slice(root.length + 1));
      if (target === "" || target.endsWith("/")) target += "index.html";
      if (!pages.has(target) && !assets.has(target)) {
        problems.push(`${where} names no file`);
        continue;
      }
      const anchor = url.hash ? decodeURIComponent(url.hash.slice(1)) : "";
      if (anchor && pages.has(target) && !idsOf(target).has(anchor))
        problems.push(`${where} names no heading`);
    }
  }
  return problems;
}

/** A page of the help besides the manual, with its detail. */
const livePage = new RegExp(`^/(${livePageNames.join("|")})?(/|$)`);

/** Every link of a page the resident serves leads to its own routes. */
function checkLocal(file: string, html: string, bundle: DocsBundle): string[] {
  const problems: string[] = [];
  const local = siteLinks("local");
  const pages = new Set(bundle.pages.map((page) => page.path));
  for (const match of html.matchAll(/<a\b[^>]*?\shref="([^"]*)"/g)) {
    const raw = match[1].replace(/&amp;/g, "&");
    const where = `${file} (local): href="${raw}"`;
    if (raw.startsWith(bundle.site.url) || raw.includes("aymericbeaumet.github.io/flash")) {
      problems.push(`${where} leaves for the published site`);
      continue;
    }
    if (/^[a-z][a-z\d+.-]*:/i.test(raw) || raw.startsWith("#")) continue;
    const url = new URL(raw, "http://127.0.0.1:4242");
    if (url.pathname === local.root || url.pathname.startsWith(`${local.root}/`)) {
      const path = decodeURIComponent(url.pathname.slice(local.root.length + 1));
      if (!pages.has(path) && !bundle.files.includes(path)) problems.push(`${where} names no page`);
      continue;
    }
    if (!livePage.test(url.pathname)) problems.push(`${where} is not a page of the help`);
  }
  return problems;
}

function favicon() {
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><rect width="24" height="24" rx="5" fill="#0e1115"/><path d="m13 2-9 12h7l-1 8 10-13h-7z" fill="none" stroke="#d4ab5f" stroke-width="1.6" stroke-linejoin="round"/></svg>`;
  return `data:image/svg+xml,${encodeURIComponent(svg)}`;
}

/**
 * The published site: one prerendered page per manual page, readable without
 * JavaScript. A page is the site's app around its article: the app hydrates
 * from the navigation asset all pages share, and the article is HTML alone,
 * with nothing left for a hydration, set into the app's empty reading area.
 * The navigation names the search's two files (`src/site/assets.ts`); the
 * manual's Markdown is not published.
 *
 * Each run builds in its own directory under `dist-site/` (inside the package,
 * so the server render resolves its dependencies) and removes it afterwards:
 * two builds of one checkout, such as the unit tests and `build:site`, never
 * share intermediate files.
 */
async function writeSite(bundle: DocsBundle, out: string) {
  await mkdir(join(inspector, "dist-site"), { recursive: true });
  const work = await mkdtemp(join(inspector, "dist-site", "build-"));
  let built: { pages: number; aliases: number; problems: string[] };
  try {
    built = await renderSite(bundle, out, work);
  } finally {
    await rm(work, { recursive: true, force: true });
  }
  if (built.problems.length) {
    console.error(
      `The published site has ${built.problems.length} broken ${built.problems.length === 1 ? "link" : "links"}:`,
    );
    for (const problem of built.problems) console.error(`  ${problem}`);
    process.exit(1);
  }
  console.log(`Built ${built.pages} pages and ${built.aliases} aliases into ${out}`);
}

async function renderSite(bundle: DocsBundle, out: string, work: string) {
  const { build } = await import("vite");
  await build({
    root: inspector,
    mode: "site",
    logLevel: "warn",
    build: { outDir: join(work, "client"), emptyOutDir: true },
  });
  await build({
    root: inspector,
    mode: "site",
    logLevel: "warn",
    build: { ssr: "src/site/server.ts", outDir: join(work, "server"), emptyOutDir: true },
  });
  const { renderPage } = (await import(pathToFileURL(join(work, "server", "server.js")).href)) as {
    renderPage: Renderer;
  };
  const template = await readFile(join(work, "client", "site.html"), "utf8");
  for (const marker of ["<!--site-head-->", "<!--site-body-->"]) {
    if (!template.includes(marker)) throw new Error(`site.html lost its ${marker} marker`);
  }

  const links = siteLinks("public", bundle.site);
  const root = links.root;
  await rm(out, { recursive: true, force: true });
  await mkdir(out, { recursive: true });
  const html = new Map<string, string>();
  const problems: string[] = [];
  const assets = new Set<string>();
  /** A file every page shares, named by its content so it caches for good. */
  const asset = async (name: string, value: unknown) => {
    const text = JSON.stringify(value);
    const file = `_app/${hashed(name, "json", text)}`;
    await write(join(out, file), text);
    assets.add(file);
    return file;
  };
  // The search in two files, read one after the other: the outline answers
  // by title or heading while the text of every section is on its way.
  const search = splitSections(searchSections(bundle));
  const index: SiteIndex = {
    ...docsIndex(bundle),
    search: {
      outline: await asset("search-outline", search.outline),
      text: await asset("search-text", search.text),
    },
  };
  const navigationFile = await asset("nav", index);
  const speculation = `<script type="speculationrules">${scriptJSON(speculationRules(root))}</script>`;
  const siteName = escapeHTML(bundle.site.name);
  const card = escapeHTML(new URL(socialCard, bundle.site.url).href);
  const cardAlt = escapeHTML(socialCardAlt);
  const descriptions = new Map<string, string>();
  interface PageMeta {
    title: string;
    description: string;
    ogType: "website" | "article";
    canonical?: string;
    noindex?: boolean;
    jsonLD?: Record<string, unknown>;
  }
  const page = (route: string, metaFor: (article?: string) => PageMeta) => {
    const rendered = renderPage("public", bundle, route);
    const article =
      rendered.article !== undefined ? withoutHydrationMarkers(rendered.article) : undefined;
    const meta = metaFor(article);
    const title = escapeHTML(meta.title);
    const description = escapeHTML(meta.description);
    const head = [
      `<title>${title}</title>`,
      `<meta name="description" content="${description}" />`,
      ...(meta.noindex ? [`<meta name="robots" content="noindex" />`] : []),
      ...(meta.canonical ? [`<link rel="canonical" href="${escapeHTML(meta.canonical)}" />`] : []),
      `<link rel="icon" href="${favicon()}" />`,
      `<meta property="og:type" content="${meta.ogType}" />`,
      `<meta property="og:site_name" content="${siteName}" />`,
      `<meta property="og:title" content="${title}" />`,
      `<meta property="og:description" content="${description}" />`,
      ...(meta.canonical
        ? [`<meta property="og:url" content="${escapeHTML(meta.canonical)}" />`]
        : []),
      `<meta property="og:image" content="${card}" />`,
      `<meta property="og:image:width" content="1280" />`,
      `<meta property="og:image:height" content="640" />`,
      `<meta property="og:image:alt" content="${cardAlt}" />`,
      `<meta name="twitter:card" content="summary_large_image" />`,
      `<meta name="twitter:title" content="${title}" />`,
      `<meta name="twitter:description" content="${description}" />`,
      `<meta name="twitter:image" content="${card}" />`,
      `<meta name="twitter:image:alt" content="${cardAlt}" />`,
      ...(meta.jsonLD
        ? [`<script type="application/ld+json">${scriptJSON(meta.jsonLD)}</script>`]
        : []),
      // What the page hydrates from: the address it was rendered for, and
      // the navigation, fetched while the script loads.
      `<meta name="flash-route" content="${escapeHTML(route)}" />`,
      `<link rel="preload" as="fetch" crossorigin="anonymous" id="flash-nav" href="${escapeHTML(`${root}/${navigationFile}`)}" />`,
      // Which links the browser may fetch or render ahead of the click.
      speculation,
      ...(rendered.head ? [rendered.head] : []),
    ].join("\n    ");
    let body = rendered.body;
    if (article !== undefined) {
      if (body.match(readingArea)?.length !== 1)
        throw new Error(`${route}: the page has no single reading area for its article`);
      body = body.replace(readingArea, (_, open: string, close: string) => open + article + close);
    }
    return template.replace("<!--site-head-->", () => head).replace("<!--site-body-->", () => body);
  };
  for (const entry of bundle.pages) {
    const file = entry.path ? `${entry.path}/index.html` : "index.html";
    const route = links.page(entry.path);
    const { frontmatter } = parseFrontmatter(entry.markdown);
    html.set(
      file,
      page(route, (article) => {
        const description =
          frontmatter.description ??
          (entry.path === ""
            ? homeDescription
            : (extractDescription(article ?? "") ?? homeDescription));
        descriptions.set(entry.path, description);
        return {
          title: pageTitle(entry, bundle.site.name, frontmatter),
          description,
          ogType: entry.path === "" ? "website" : "article",
          canonical: new URL(route, bundle.site.url).href,
          noindex: !entry.listed,
          jsonLD: pageJsonLD(bundle, links, entry, description, article),
        };
      }),
    );
    const local = renderPage("local", bundle, siteLinks("local").page(entry.path));
    problems.push(...checkLocal(file, local.body, bundle));
  }
  const searchRoute = `${root}/search/`;
  html.set(
    "search/index.html",
    page(searchRoute, () => ({
      title: `Search · ${bundle.site.name}`,
      description: searchDescription,
      ogType: "website",
      canonical: new URL(searchRoute, bundle.site.url).href,
      noindex: true,
    })),
  );
  html.set(
    "404.html",
    page(`${root}/404.html`, () => ({
      title: `Page not found · ${bundle.site.name}`,
      description: notFoundDescription,
      ogType: "website",
      noindex: true,
    })),
  );
  for (const [file, text] of html) await write(join(out, file), text);
  // `:help config` names a page by alias; the published URL does too.
  const stubs = new Map<string, string>();
  for (const entry of bundle.pages) {
    for (const alias of entry.aliases) {
      stubs.set(
        `${alias}/index.html`,
        aliasStub(
          `${entry.heading ?? entry.title} · ${bundle.site.name}`,
          links.page(entry.path),
          new URL(links.page(entry.path), bundle.site.url).href,
        ),
      );
    }
  }
  for (const [file, text] of stubs) await write(join(out, file), text);

  await mkdir(join(out, "_app"), { recursive: true });
  for (const file of await readdir(join(work, "client", "_app"))) {
    await copyFile(join(work, "client", "_app", file), join(out, "_app", file));
    assets.add(`_app/${file}`);
  }
  await copyFiles(bundle, out);
  for (const file of bundle.files) assets.add(file);
  const urls = bundle.pages
    .filter((entry) => entry.listed)
    .map(
      (entry) =>
        `  <url><loc>${escapeHTML(new URL(links.page(entry.path), bundle.site.url).href)}</loc></url>`,
    );
  await write(
    join(out, "sitemap.xml"),
    `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${urls.join("\n")}\n</urlset>\n`,
  );
  await write(
    join(out, "robots.txt"),
    `User-agent: *\nAllow: /\n\nSitemap: ${new URL("sitemap.xml", bundle.site.url).href}\n`,
  );
  await write(join(out, "llms.txt"), buildLlmsTxt(bundle, links, descriptions));
  await write(join(out, ".nojekyll"), "");
  await copyFile(join(docsDirectory, "assets", socialCard), join(out, socialCard));
  for (const file of ["sitemap.xml", "robots.txt", "llms.txt", socialCard]) assets.add(file);

  problems.push(...checkPublished(new Map([...html, ...stubs]), assets, root, bundle.site.url));
  for (const [file, text] of html) {
    if (file !== "search/index.html" && file !== "404.html" && !text.includes("<article"))
      problems.push(`${file}: the page rendered no article`);
  }
  return { pages: html.size, aliases: stubs.size, problems };
}

const isEntrypoint =
  process.argv[1] !== undefined &&
  realpathSync(resolve(process.argv[1])) === realpathSync(fileURLToPath(import.meta.url));
if (isEntrypoint) {
  const [command, target, ...options] = process.argv.slice(2);
  const revision = options
    .find((option) => option.startsWith("--revision="))
    ?.slice("--revision=".length);
  if (revision !== undefined && !/^[0-9a-f]{40}$/.test(revision))
    throw new Error(`--revision takes a full commit hash, not ${revision}`);
  const { bundle, problems } = await loadDocs();
  if (problems.length) fail(problems);
  switch (command) {
    case "check":
      console.log(`Checked ${bundle.pages.length} pages: every link and anchor resolves`);
      break;
    case "bundle":
      if (!target) throw new Error("usage: site.ts bundle <directory>");
      await writeBundle(bundle, target, revision);
      console.log(`Bundled ${bundle.pages.length} pages into ${target}`);
      break;
    case "site":
      if (!target) throw new Error("usage: site.ts site <directory>");
      await writeSite(bundle, target);
      break;
    default:
      throw new Error("usage: site.ts check | bundle <directory> | site <directory>");
  }
}
