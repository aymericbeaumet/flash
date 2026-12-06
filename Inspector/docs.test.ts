import assert from "node:assert/strict";
import test from "node:test";
import { bundleDocs, checkLinks, searchSections } from "./scripts/docs-bundle.ts";
import { loadDocs } from "./scripts/docs-source.ts";
import {
  buildLlmsTxt,
  extractDescription,
  extractFAQ,
  homeDescription,
  pageJsonLD,
  pageTitle,
  truncateDescription,
} from "./scripts/site.ts";
import {
  isLivePath,
  livePageNames,
  Manual,
  pathOf,
  siteLinks,
  type DocsBundle,
  type SiteLinks,
} from "./src/lib/docsite.ts";
import { allCodeDocTargets } from "./src/lib/code-links.ts";
import { commandDocs, modeDoc, topicDocs } from "./src/lib/command-docs.ts";
import { highlight } from "./src/lib/highlight.ts";
import { decodeEntities, parseFrontmatter, renderUncached } from "./src/lib/markdown.ts";
import {
  routeOf,
  slugify,
  textOf,
  type MdElement,
  type MdNode,
  type RenderContext,
} from "./src/lib/markdown-tree.ts";
import table from "./src/lib/help-routes.json" with { type: "json" };
import { parseRoute, useSite } from "./src/lib/routes.ts";
import { sharedCrumbs, trailRoute } from "./src/lib/shell.ts";
import { joinSections, splitSections, type SiteIndex } from "./src/site/assets.ts";
import { speculationRules } from "./src/site/navigation.ts";

const site = { url: "https://example.github.io/flash/" };
const local = siteLinks("local");
const published = siteLinks("public", site);
/** An address of the resident's help, which the published site never links. */
const helpAddress = new RegExp(`localhost|127\\.0\\.0\\.1|^/(${table.pages.join("|")})(/|$)`);

/** A small manual: nav.json and its files. */
function fixture(
  pages: Record<string, string>,
  files: string[] = [],
  nav?: unknown,
  unlisted: string[] = [],
) {
  const markdown = new Map(Object.entries(pages));
  const navJSON = JSON.stringify({
    site: {
      name: "Flash",
      description: "d",
      url: site.url,
      repository: "https://github.com/o/r",
      repository_name: "o/r",
      edit: "https://github.com/o/r/edit/main/docs/",
    },
    unlisted,
    nav:
      nav ??
      Object.keys(pages)
        .filter((file) => !unlisted.includes(file))
        .map((file) => ({ title: file, page: file })),
  });
  return bundleDocs(navJSON, markdown, files);
}

function render(bundle: DocsBundle, links: SiteLinks, file: string) {
  const manual = new Manual(bundle, links);
  const page = bundle.pages.find((candidate) => candidate.file === file)!;
  return renderUncached(page.markdown, manual.context(file));
}

/** Every `href` and `src` in a tree, in order. */
function hrefsOf(nodes: MdNode[]): string[] {
  return find(nodes, (node) => node.attrs?.href !== undefined || node.attrs?.src !== undefined).map(
    (node) => node.attrs!.href ?? node.attrs!.src!,
  );
}

function find(nodes: MdNode[], predicate: (node: MdElement) => boolean): MdElement[] {
  const out: MdElement[] = [];
  const walk = (list: MdNode[]) => {
    for (const node of list) {
      if (typeof node === "string") continue;
      if (predicate(node)) out.push(node);
      walk(node.children ?? []);
    }
  };
  walk(nodes);
  return out;
}

test("route paths follow the files: a README is its directory's index", () => {
  assert.equal(routeOf("README.md"), "");
  assert.equal(routeOf("normal-mode.md"), "normal-mode");
  assert.equal(routeOf("alternatives/README.md"), "alternatives");
  assert.equal(routeOf("alternatives/neru.md"), "alternatives/neru");
});

test("the resident and the published site spell the same page and file", () => {
  assert.equal(local.page(""), "/docs");
  assert.equal(
    local.page("alternatives/neru", "migrate-from-neru"),
    "/docs/alternatives/neru#migrate-from-neru",
  );
  assert.equal(local.file("examples/statusbar/flash.toml"), "/docs/examples/statusbar/flash.toml");
  assert.equal(published.page(""), "/flash/");
  assert.equal(
    published.page("alternatives/neru", "migrate-from-neru"),
    "/flash/alternatives/neru/#migrate-from-neru",
  );
  assert.equal(
    published.file("examples/statusbar/flash.toml"),
    "/flash/examples/statusbar/flash.toml",
  );
  assert.equal(pathOf(published, "/flash/alternatives/neru/"), "alternatives/neru");
  assert.equal(pathOf(published, "/elsewhere/"), null);
});

/**
 * One page table, the server's (`help-routes.json`): the router answers every
 * page of it, and the manual may link each one but its own as a live page.
 */
test("the router and the manual's live links read the server's page table", () => {
  assert.ok(table.pages.includes("telemetry") && table.pages.includes("docs"));
  for (const name of table.pages) {
    assert.equal(parseRoute({ pathname: `/${name}`, search: "" }, local).page, name);
    assert.equal(
      parseRoute({ pathname: `/${name}/tmux`, search: "" }, local).page,
      name === "docs" || table.detailPages.includes(name) ? name : "not-found",
    );
    assert.equal(isLivePath(`/${name}`), name !== "docs", name);
  }
  assert.equal(isLivePath("/"), true);
  const { problems } = fixture({
    "README.md": `# Home\n\n${livePageNames.map((name) => `[${name}](/${name})`).join(" ")}\n`,
  });
  assert.deepEqual(problems, []);
});

test("each site parses its own page addresses; files load as they are", () => {
  assert.deepEqual(parseRoute({ pathname: "/docs", search: "" }, local), {
    page: "docs",
    param: "",
  });
  assert.deepEqual(parseRoute({ pathname: "/docs/alternatives/neru", search: "" }, local), {
    page: "docs",
    param: "alternatives/neru",
  });
  assert.equal(parseRoute({ pathname: "/guides/hints", search: "" }, local).page, "not-found");
  assert.equal(
    parseRoute({ pathname: "/docs/examples/statusbar/flash.toml", search: "" }, local).page,
    "not-found",
  );
  assert.deepEqual(parseRoute({ pathname: "/flash/", search: "" }, published), {
    page: "docs",
    param: "",
  });
  assert.deepEqual(parseRoute({ pathname: "/flash/alternatives/neru/", search: "" }, published), {
    page: "docs",
    param: "alternatives/neru",
  });
  assert.deepEqual(parseRoute({ pathname: "/flash/search/", search: "?q=grid" }, published), {
    page: "search",
    param: "grid",
  });
  assert.equal(
    parseRoute({ pathname: "/flash/404.html", search: "" }, published).page,
    "not-found",
  );
  assert.equal(parseRoute({ pathname: "/mappings", search: "" }, published).page, "not-found");
});

test("heading ids follow the manual's slugs, repeated ones numbered, with permalinks", () => {
  assert.equal(slugify("Übersicht — the `flash.toml` keys!"), "ubersicht-the-flashtoml-keys");
  const { bundle } = fixture({ "README.md": "# Home\n\n## Setup\n\n### Setup\n\n## A  --  B\n" });
  const rendered = render(bundle, published, "README.md");
  assert.equal(rendered.title, "Home");
  assert.deepEqual(
    rendered.headings.map((heading) => heading.id),
    ["setup", "setup_1", "a-b"],
  );
  const anchors = find(rendered.nodes, (node) => node.attrs?.class === "heading-anchor");
  assert.deepEqual(
    anchors.map((node) => node.attrs?.href),
    ["#setup", "#setup_1", "#a-b"],
  );
  assert.equal(textOf(rendered.nodes).includes("Home"), false, "the title leaves the body");
});

test("relative pages, directories, anchors and files resolve to each site's routes", () => {
  const { bundle, problems } = fixture(
    {
      "README.md":
        "# Home\n\n[neru](alternatives/neru.md#why) [all](alternatives/) [toml](examples/flash.toml) [here](#home-section)\n\n## Home section\n",
      "alternatives/README.md": "# Alternatives\n\n[home](../README.md) [neru](neru.md)\n",
      "alternatives/neru.md": "# Neru\n\n## Why\n",
    },
    ["examples/flash.toml"],
  );
  assert.deepEqual(problems, []);
  // The last one is the heading's own permalink.
  assert.deepEqual(hrefsOf(render(bundle, local, "README.md").nodes), [
    "/docs/alternatives/neru#why",
    "/docs/alternatives",
    "/docs/examples/flash.toml",
    "#home-section",
    "#home-section",
  ]);
  assert.deepEqual(hrefsOf(render(bundle, published, "README.md").nodes), [
    "/flash/alternatives/neru/#why",
    "/flash/alternatives/",
    "/flash/examples/flash.toml",
    "#home-section",
    "#home-section",
  ]);
  assert.deepEqual(hrefsOf(render(bundle, published, "alternatives/README.md").nodes), [
    "/flash/",
    "/flash/alternatives/neru/",
  ]);
  assert.deepEqual(checkLinks(bundle, local), []);
});

test("a link into the published site is an internal link on both sites", () => {
  const { bundle } = fixture({
    "README.md":
      "# Home\n\n[guide](https://example.github.io/flash/guide/#start) [repo](https://github.com/o/r)\n",
    "guide.md": "# Guide\n\n## Start\n",
  });
  assert.deepEqual(hrefsOf(render(bundle, local, "README.md").nodes), [
    "/docs/guide#start",
    "https://github.com/o/r",
  ]);
  assert.deepEqual(hrefsOf(render(bundle, published, "README.md").nodes), [
    "/flash/guide/#start",
    "https://github.com/o/r",
  ]);
  const external = find(
    render(bundle, local, "README.md").nodes,
    (node) => node.attrs?.href === "https://github.com/o/r",
  )[0];
  assert.equal(external.attrs?.target, "_blank");
  assert.equal(external.attrs?.["data-external"], "github.com");
});

test("only files the help can serve may sit beside the pages", () => {
  const { problems } = fixture({ "README.md": "# Home\n" }, [
    "examples/flash.toml",
    "assets/logo.svg",
    "assets/my image.png",
  ]);
  assert.deepEqual(
    problems.map((problem) => problem.file),
    ["assets/logo.svg", "assets/my image.png"],
  );
});

test("broken links fail the check as a strict build would", () => {
  const { bundle, problems } = fixture(
    {
      "README.md":
        "# Home\n\n[gone](missing.md) [anchor](guide.md#nowhere) [here](#nowhere) [abs](/docs/guide) [up](../outside.md) [file](missing.toml) [js](javascript:alert(1))\n",
      "guide.md": "# Guide\n",
      "orphan.md": "# Orphan\n",
    },
    [],
    [
      { title: "Home", page: "README.md" },
      { title: "Guide", page: "guide.md" },
      { title: "Gone", page: "nope.md" },
    ],
  );
  assert.deepEqual(
    problems.map((problem) => problem.message),
    ["nope.md does not exist", "is neither in the navigation nor unlisted in nav.json"],
  );
  const messages = checkLinks(bundle, published).map((problem) => problem.message);
  for (const expected of [
    "missing page missing.md",
    "no heading #nowhere on guide",
    "no heading #nowhere on this page",
    "absolute link /docs/guide",
    "leaves docs/",
    "missing file missing.toml",
    "unsupported scheme",
  ]) {
    assert.ok(
      messages.some((message) => message.includes(expected)),
      `${expected} in ${messages.join(" | ")}`,
    );
  }
  // A dropped link keeps its text and loses its destination.
  const rendered = render(bundle, published, "README.md");
  assert.ok(find(rendered.nodes, (node) => node.tag === "a" && !node.attrs?.href).length >= 5);
});

test("tables keep their alignment; admonitions, images, task lists and raw HTML render", () => {
  const { bundle } = fixture(
    {
      "README.md": [
        "# Home",
        "",
        "| Key | Count |",
        "|:----|------:|",
        "| `f` | 2 |",
        "",
        '!!! warning "Mind the tap"',
        "    Secure input stops **capture**.",
        "",
        "    A second paragraph.",
        "",
        "!!! note",
        "    Plain.",
        "",
        "![Hero](assets/hero.png) ![Remote](https://example.com/x.png)",
        "",
        "- [x] done",
        "- [ ] open",
        "",
        "<details><summary>More</summary>",
        "",
        "Inside <kbd>f</kbd> <script>alert(1)</script> &amp; &rarr;",
        "",
        "</details>",
      ].join("\n"),
    },
    ["assets/hero.png"],
  );
  const nodes = render(bundle, published, "README.md").nodes;
  const cells = find(nodes, (node) => node.tag === "th" || node.tag === "td");
  assert.deepEqual(
    cells.map((cell) => cell.attrs?.class),
    ["align-left", "align-right", "align-left", "align-right"],
  );
  const admonitions = find(nodes, (node) => node.attrs?.class?.startsWith("admonition ") ?? false);
  assert.deepEqual(
    admonitions.map((node) => node.attrs?.class),
    ["admonition warning", "admonition note"],
  );
  assert.equal(textOf(admonitions[0].children!.slice(0, 1)), "Mind the tap");
  assert.equal(find(admonitions[0].children!, (node) => node.tag === "p").length, 3);
  assert.equal(textOf(admonitions[1].children!.slice(0, 1)), "Note");
  const images = find(nodes, (node) => node.tag === "img");
  assert.deepEqual(
    images.map((node) => node.attrs?.src),
    ["/flash/assets/hero.png"],
    "only the manual's own files load",
  );
  assert.deepEqual(
    find(nodes, (node) => node.tag === "input").map((node) => node.attrs?.checked ?? ""),
    ["checked", ""],
  );
  assert.equal(find(nodes, (node) => node.tag === "script").length, 0);
  assert.equal(find(nodes, (node) => node.tag === "details").length, 1);
  assert.equal(find(nodes, (node) => node.tag === "kbd").length, 1);
  assert.ok(textOf(nodes).includes("& →"));
  assert.ok(
    find(nodes, (node) => Object.keys(node.attrs ?? {}).some((name) => name.startsWith("on")))
      .length === 0,
  );
});

test("fenced code is highlighted without changing its text", () => {
  const toml = '[statusbar]\nenabled = true # on\ntemplate = "#{flash.mode}"\nlines = 3\n';
  const runs = highlight(toml, "toml");
  assert.equal(runs.map((run) => run.text).join(""), toml);
  assert.deepEqual(
    runs.filter((run) => run.kind).map((run) => [run.kind, run.text]),
    [
      ["section", "[statusbar]"],
      ["key", "enabled"],
      ["keyword", "true"],
      ["comment", "# on"],
      ["key", "template"],
      ["string", '"#{flash.mode}"'],
      ["key", "lines"],
      ["number", "3"],
    ],
  );
  const shell = 'flash mouse target --scope=system # go\necho "$HOME"';
  assert.equal(
    highlight(shell, "sh")
      .map((run) => run.text)
      .join(""),
    shell,
  );
  assert.deepEqual(highlight("plain <b>", "text"), [{ text: "plain <b>" }]);
  const { bundle } = fixture({ "README.md": "# Home\n\n```toml\na = 1\n```\n" });
  const pre = find(render(bundle, local, "README.md").nodes, (node) => node.tag === "pre")[0];
  assert.equal(pre.attrs?.["data-language"], "toml");
  assert.equal(textOf(pre.children!), "a = 1");
});

test("a plugin's guide links app routes, other guides and manual pages", () => {
  const context: RenderContext = {
    hasFile: (path) => path === "configuration.md",
    href: (target) =>
      target.kind === "route"
        ? target.path
        : target.kind === "page"
          ? local.page(target.path, target.anchor)
          : undefined,
    topic: (name) => (name === "hints" ? "/docs/hints" : undefined),
    command: (name) => `/commands?q=${name}`,
    siteURL: site.url,
  };
  const guide = renderUncached(
    "# G\n\n[map](/mappings) [ref](configuration.md#keys) `:help hints` `:quit` `hints`\n",
    context,
  );
  assert.deepEqual(hrefsOf(guide.nodes), [
    "/mappings",
    "/docs/configuration#keys",
    "/docs/hints",
    "/commands?q=:quit",
    "/docs/hints",
  ]);
});

test("the manual links `:help <page>` and the help's live pages, which the published site names as text", () => {
  const { bundle, problems } = fixture(
    {
      "README.md":
        "# Home\n\nSee [your mappings](/mappings?q=gg), the [homepage](/) and `:help config`; `:quit` and `config` stay code.\n",
      "configuration.md": "# Configuration\n",
    },
    [],
    [
      { title: "Home", page: "README.md" },
      { title: "Configuration", page: "configuration.md", aliases: ["config"] },
    ],
  );
  assert.deepEqual(problems, []);
  assert.deepEqual(hrefsOf(render(bundle, local, "README.md").nodes), [
    "/mappings?q=gg",
    "/",
    "/docs/configuration",
  ]);
  const published_ = render(bundle, published, "README.md").nodes;
  assert.deepEqual(hrefsOf(published_), ["/flash/configuration/"]);
  assert.deepEqual(
    find(published_, (node) => node.attrs?.class === "live-link").map((node) =>
      textOf(node.children!),
    ),
    ["your mappings", "homepage"],
  );
  // Any other absolute path is still an error.
  const broken = fixture({
    "README.md": "# Home\n\n[x](/docs/configuration) [y](/guides/hints)\n",
  }).bundle;
  assert.equal(checkLinks(broken, local).length, 2);
});

test("aliases route to their page on both sites, and name nothing else", () => {
  const { bundle, problems } = fixture(
    { "README.md": "# Home\n", "configuration.md": "# Configuration\n" },
    [],
    [
      { title: "Home", page: "README.md", aliases: ["overview"] },
      { title: "Configuration", page: "configuration.md", aliases: ["config"] },
    ],
  );
  assert.deepEqual(problems, []);
  for (const links of [local, published]) {
    const manual = new Manual(bundle, links);
    assert.equal(manual.page("config")?.path, "configuration");
    assert.equal(manual.page("overview")?.path, "");
  }
  const clashes = fixture(
    { "README.md": "# Home\n", "configuration.md": "# Configuration\n", "config.md": "# C\n" },
    [],
    [
      { title: "Home", page: "README.md", aliases: ["config", "search", "Two Words"] },
      { title: "Configuration", page: "configuration.md", aliases: ["home-again", "home-again"] },
      { title: "Config", page: "config.md" },
    ],
  ).problems.map((problem) => problem.message);
  assert.ok(
    clashes.some((message) => message.includes("alias config names another page")),
    clashes.join(" | "),
  );
  assert.ok(
    clashes.some((message) => message.includes("alias search names another page")),
    clashes.join(" | "),
  );
  assert.ok(
    clashes.some((message) => message.includes("Two Words is not one lowercase word")),
    clashes.join(" | "),
  );
  assert.ok(
    clashes.some((message) => message.includes("alias home-again also names")),
    clashes.join(" | "),
  );
});

test("the resident's copy pins repository links to its commit; the published site keeps main", () => {
  const { bundle } = fixture({
    "README.md":
      "# Home\n\n[guide](https://github.com/o/r/blob/main/AGENTS.md) [tree](https://github.com/o/r/tree/main/Plugins) [edit](https://github.com/o/r/edit/main/docs/README.md)\n",
  });
  assert.deepEqual(hrefsOf(render(bundle, published, "README.md").nodes), [
    "https://github.com/o/r/blob/main/AGENTS.md",
    "https://github.com/o/r/tree/main/Plugins",
    "https://github.com/o/r/edit/main/docs/README.md",
  ]);
  const pinned = { ...bundle, revision: "a".repeat(40) };
  assert.deepEqual(hrefsOf(render(pinned, local, "README.md").nodes), [
    `https://github.com/o/r/blob/${"a".repeat(40)}/AGENTS.md`,
    `https://github.com/o/r/tree/${"a".repeat(40)}/Plugins`,
    "https://github.com/o/r/edit/main/docs/README.md",
  ]);
});

test("a config: link lands on the reference file's line, and an unknown table fails the build", () => {
  const config =
    '[mode]\nsequence_timeout_ms = 1000\n\n[mode.normal]\n# leader = false\nleader = "\\\\"\n\n# [mode.layers.resize]\n# label = "RESIZE"\n';
  const markdown = new Map(
    Object.entries({
      "README.md":
        "# Home\n\n[leader](config:mode.normal.leader) [layer](config:mode.layers.resize) [label](config:mode.layers.resize.label) [gone](config:mode.nothing)\n",
    }),
  );
  const navJSON = JSON.stringify({
    site: {
      name: "Flash",
      description: "d",
      url: site.url,
      repository: "https://github.com/o/r",
      repository_name: "o/r",
      edit: "https://github.com/o/r/edit/main/docs/",
    },
    nav: [{ title: "Home", page: "README.md" }],
  });
  const { bundle } = bundleDocs(navJSON, markdown, [], config);
  assert.equal(
    bundle.config?.lines["mode.normal.leader"],
    6,
    "the real key wins over its commented example",
  );
  assert.deepEqual(hrefsOf(render(bundle, published, "README.md").nodes), [
    "https://github.com/o/r/blob/main/config.default.toml#L6",
    "https://github.com/o/r/blob/main/config.default.toml#L8",
    "https://github.com/o/r/blob/main/config.default.toml#L9",
  ]);
  const pinned = { ...bundle, revision: "b".repeat(40) };
  assert.ok(
    hrefsOf(render(pinned, local, "README.md").nodes)[0].includes(
      `/blob/${"b".repeat(40)}/config.default.toml#L6`,
    ),
  );
  assert.deepEqual(
    checkLinks(bundle, published).map((problem) => problem.message),
    ["config:mode.nothing: no mode.nothing in config.default.toml"],
  );
});

/** The live pages link commands and modes to these pages and headings. */
test("every command and mode documentation target is a real page and heading", async () => {
  const { bundle } = await loadDocs();
  const manual = new Manual(bundle, local);
  const targets = [
    ...Object.entries(commandDocs),
    ...Object.entries(topicDocs),
    ...allCodeDocTargets(),
    ...[
      "all",
      "normal",
      "text",
      "visual",
      "insert",
      "command",
      "terminal",
      "hyper",
      "hold",
      "layers.resize",
    ].map((mode) => [`mode ${mode}`, modeDoc(mode)] as const),
  ];
  for (const [name, target] of targets) {
    const page = manual.page(target.page);
    assert.ok(page, `${name}: no page ${target.page}`);
    if (!target.anchor) continue;
    const ids = new Set(renderUncached(page!.markdown, manual.context(page!.file)).ids);
    assert.ok(ids.has(target.anchor), `${name}: no heading #${target.anchor} on ${target.page}`);
  }
});

/** Every in-app topic name and alias `:help` took still opens a page. */
test("every former help topic name routes to a manual page", async () => {
  const { bundle } = await loadDocs();
  const manual = new Manual(bundle, local);
  for (const name of [
    "overview",
    "help",
    "getting-started",
    "start",
    "hints",
    "hint",
    "mouse",
    "mouse-grid",
    "grid",
    "pointer",
    "mappings",
    "flashlight",
    "normal-mode",
    "commands",
    "config",
    "configuration",
    "clipboard",
    "statusbar",
    "status-bar",
    "status-format",
    "formats",
    "widgets",
    "widget",
    "monitors",
    "monitor",
    "popups",
    "popup",
    "terminal",
    "plugins",
    "privacy",
    "permissions",
    "troubleshooting",
    "doctor",
    "diagnostics",
    "development",
    "architecture",
    "manual",
    "docs",
    "reference",
    "alternatives",
  ]) {
    assert.ok(manual.page(name), `:help ${name}`);
  }
});

/** Every internal link of every real page, in both spellings. */
test("the manual's links stay on their own site", async () => {
  const { bundle, problems } = await loadDocs();
  assert.deepEqual(
    problems,
    [],
    problems.map((problem) => `docs/${problem.file}: ${problem.message}`).join("\n"),
  );
  assert.ok(bundle.pages.length > 50);
  for (const [links, own, foreign] of [
    [
      local,
      new RegExp(`^/(docs(/|$|#)|(${livePageNames.join("|")})?([?#]|$))`),
      /aymericbeaumet\.github\.io\/flash|^\/flash\//,
    ],
    [published, /^\/flash\//, helpAddress],
  ] as const) {
    const manual = new Manual(bundle, links);
    for (const page of bundle.pages) {
      for (const href of hrefsOf(renderUncached(page.markdown, manual.context(page.file)).nodes)) {
        assert.doesNotMatch(href, foreign, `${links.mode} docs/${page.file} links ${href}`);
        if (/^[a-z][a-z\d+.-]*:/i.test(href) || href.startsWith("#")) continue;
        assert.match(href, own, `${links.mode} docs/${page.file} links ${href}`);
      }
    }
  }
});

test("search sections land on the rendered heading ids", async () => {
  const { bundle } = await loadDocs();
  const sections = searchSections(bundle);
  const manual = new Manual(bundle, published);
  for (const page of bundle.pages) {
    const ids = new Set(renderUncached(page.markdown, manual.context(page.file)).ids);
    for (const section of sections.filter(
      (candidate) => candidate.path === page.path && candidate.id,
    ))
      assert.ok(ids.has(section.id!), `${page.file}#${section.id}`);
  }
  assert.ok(sections.some((section) => section.path === "normal-mode" && section.heading));
  // The published site ships them as an outline and its text.
  const { outline, text } = splitSections(sections);
  assert.deepEqual(joinSections(outline, text), sections);
  assert.equal(outline.length, new Set(sections.map((section) => section.path)).size);
});

/**
 * The whole published site: every page prerendered through its app, the
 * build's own checks of each page for both sites (it renders the help's
 * spelling too and fails on a link to the published site), then every href
 * of the published HTML read back here.
 */
test("the published site builds, and its pages link only within it", async () => {
  const { execFile } = await import("node:child_process");
  const { mkdir, mkdtemp, readdir, readFile, rm, writeFile } = await import("node:fs/promises");
  const { join, relative } = await import("node:path");
  const { tmpdir } = await import("node:os");
  const out = await mkdtemp(join(tmpdir(), "flash-site-"));
  const other = await mkdtemp(join(tmpdir(), "flash-site-"));
  const build = (directory: string) =>
    new Promise<void>((resolve, reject) => {
      execFile(
        process.execPath,
        ["scripts/site.ts", "site", directory],
        { cwd: import.meta.dirname },
        (error, _stdout, stderr) =>
          error ? reject(new Error(stderr || error.message)) : resolve(),
      );
    });
  const files = async (root: string, directory = root): Promise<string[]> => {
    const found: string[] = [];
    for (const entry of await readdir(directory, { withFileTypes: true })) {
      if (entry.isDirectory()) found.push(...(await files(root, join(directory, entry.name))));
      else found.push(relative(root, join(directory, entry.name)));
    }
    return found.sort();
  };
  // Another build of this checkout, as `build:site` beside these tests: its
  // intermediate files are its own.
  const work = join(import.meta.dirname, "dist-site");
  await mkdir(work, { recursive: true });
  const foreign = await mkdtemp(join(work, "build-"));
  await writeFile(join(foreign, "site.html"), "another build");
  try {
    await Promise.all([build(out), build(other)]);
    const built = await files(out);
    assert.deepEqual(await files(other), built);
    assert.equal(await readFile(join(foreign, "site.html"), "utf8"), "another build");
    const left = (await readdir(work))
      .filter((name) => name.startsWith("build-"))
      .map((name) => join(work, name));
    assert.deepEqual(left, [foreign], "a build removes its own intermediate files");
    // What every page shares is under `_app/`, named by its content: the
    // navigation each page preloads, which names the search's two files.
    // The manual's Markdown and its sections in one file are not published.
    assert.ok(!built.includes("docs.json") && !built.includes("search.json"));
    const home = await readFile(join(out, "index.html"), "utf8");
    assert.ok(home.includes('class="landing-hero'), "the home page renders the landing hero");
    assert.ok(
      home.includes("brew install --cask aymericbeaumet/tap/flash"),
      "the landing hero includes the install command",
    );
    assert.ok(
      home.includes('/flash/assets/hints-calculator.gif"'),
      "the landing hero includes the hints animation",
    );
    assert.match(
      home,
      /<img src="\/flash\/assets\/hints-calculator\.gif"[^>]*width="570" height="810"/,
    );
    assert.equal(home.match(/<aside class="sidebar/g)?.length, 1, "one navigation sidebar");
    const repoLink = home.match(/<a\b[^>]*class="connection repository"[^>]*>[\s\S]*?<\/a>/)?.[0];
    assert.ok(repoLink, "the home page renders the topbar repository link");
    assert.ok(
      repoLink.includes('aria-label="Flash on GitHub"'),
      "the topbar repository link carries aria-label",
    );
    assert.match(
      repoLink,
      /<svg\b[^>]*viewBox="0 0 16 16"[^>]*>/,
      "the topbar repository link renders the inline Octocat icon",
    );
    assert.ok(!home.includes('class="topics'), "no second documentation sidebar");
    assert.ok(!home.includes("Your Flash"), "the published site omits local-only chrome");
    assert.ok(!home.includes("Your live reference"), "the landing omits local-only prose");
    assert.ok(
      !/<details\b[^>]*\bopen\b/.test(home),
      "nested groups start collapsed on the landing page",
    );
    const metaContent = (doc: string, attr: "name" | "property", key: string) => {
      const matches = [
        ...doc.matchAll(new RegExp(`<meta ${attr}="${key}" content="([^"]*)" \\/>`, "g")),
      ];
      return matches.map((match) => decodeEntities(match[1]));
    };
    const titleOf = (doc: string) =>
      [...doc.matchAll(/<title>([^<]*)<\/title>/g)].map((match) => decodeEntities(match[1]));
    const jsonLDOf = (doc: string) => {
      const raw = [...doc.matchAll(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/g)];
      return raw.map((match) => {
        assert.ok(!match[1].includes("</"), "JSON-LD escapes </ sequences");
        return JSON.parse(match[1]) as Record<string, unknown>;
      });
    };

    const expectedCardAlt =
      "Flash for macOS — keyboard hints, Vim mode, window tiling, and local voice dictation";
    assert.deepEqual(titleOf(home), [
      "Flash for macOS — Keyboard Hints, Vim Mode, Tiling & Local Dictation",
    ]);
    assert.deepEqual(metaContent(home, "name", "description"), [homeDescription]);
    assert.deepEqual(metaContent(home, "property", "og:type"), ["website"]);
    assert.deepEqual(metaContent(home, "property", "og:title"), titleOf(home));
    assert.deepEqual(metaContent(home, "property", "og:description"), [homeDescription]);
    assert.deepEqual(metaContent(home, "property", "og:image:alt"), [expectedCardAlt]);
    assert.deepEqual(metaContent(home, "name", "twitter:card"), ["summary_large_image"]);
    assert.deepEqual(metaContent(home, "name", "twitter:title"), titleOf(home));
    assert.deepEqual(metaContent(home, "name", "twitter:description"), [homeDescription]);
    assert.deepEqual(metaContent(home, "name", "twitter:image:alt"), [expectedCardAlt]);
    assert.equal(metaContent(home, "name", "twitter:image").length, 1);
    assert.deepEqual(metaContent(home, "name", "robots"), []);
    const homeGraph = jsonLDOf(home)[0]["@graph"] as Record<string, unknown>[];
    assert.ok(homeGraph.some((node) => node["@type"] === "SoftwareApplication"));
    const webSiteNode = homeGraph.find((node) => node["@type"] === "WebSite");
    assert.ok(webSiteNode, "home JSON-LD includes WebSite");
    assert.equal(
      (webSiteNode.potentialAction as Record<string, unknown>).target,
      "https://aymericbeaumet.github.io/flash/search/?q={search_term_string}",
    );

    const alternativesIndex = await readFile(join(out, "alternatives/index.html"), "utf8");
    assert.deepEqual(titleOf(alternativesIndex), [
      "macOS Alternatives Compared — Flash vs 100+ Tools",
    ]);

    const neru = await readFile(join(out, "alternatives/neru/index.html"), "utf8");
    assert.ok(/<details\b[^>]*\bopen\b/.test(neru), "the active page's group opens automatically");
    assert.deepEqual(titleOf(neru), ["Neru Alternative for macOS — Flash vs Neru"]);
    assert.deepEqual(metaContent(neru, "property", "og:title"), titleOf(neru));
    assert.deepEqual(metaContent(neru, "name", "twitter:title"), titleOf(neru));
    assert.deepEqual(metaContent(neru, "property", "og:type"), ["article"]);
    assert.deepEqual(metaContent(neru, "property", "og:image:alt"), [expectedCardAlt]);
    assert.deepEqual(metaContent(neru, "name", "twitter:image:alt"), [expectedCardAlt]);
    assert.ok(
      neru.includes('<a href="/flash/alternatives/">Alternatives</a>'),
      "intermediate Alternatives breadcrumb links to its index page",
    );
    const neruLD = jsonLDOf(neru)[0];
    assert.equal(neruLD["@type"], "BreadcrumbList");
    assert.deepEqual(
      (neruLD.itemListElement as { name: string }[]).map((item) => item.name),
      ["Flash", "Alternatives", "Flash and Neru"],
    );

    const comparison = await readFile(join(out, "comparison/index.html"), "utf8");
    const comparisonGraph = jsonLDOf(comparison)[0]["@graph"] as Record<string, unknown>[];
    const faqNode = comparisonGraph.find((node) => node["@type"] === "FAQPage");
    assert.ok(faqNode, "comparison JSON-LD includes FAQPage");
    const faqEntries = faqNode.mainEntity as {
      name: string;
      acceptedAnswer: { text: string };
    }[];
    assert.ok(faqEntries.length >= 1);
    for (const item of faqEntries) {
      assert.ok(
        !/<\/?(?:a|code|strong|em|p|span|br|kbd)\b/i.test(item.name) &&
          !/<\/?(?:a|code|strong|em|p|span|br|kbd)\b/i.test(item.acceptedAnswer.text),
        `HTML tag leaked into FAQ JSON-LD: ${item.name}`,
      );
    }

    const searchHtml = await readFile(join(out, "search/index.html"), "utf8");
    const notFoundHtml = await readFile(join(out, "404.html"), "utf8");
    const assetsHtml = await readFile(join(out, "assets/index.html"), "utf8");
    for (const [name, doc] of [
      ["search/index.html", searchHtml],
      ["404.html", notFoundHtml],
      ["assets/index.html", assetsHtml],
    ] as const) {
      assert.deepEqual(metaContent(doc, "name", "robots"), ["noindex"], `${name} is noindex`);
    }
    assert.ok(!notFoundHtml.includes('rel="canonical"'), "404.html omits canonical");
    assert.ok(searchHtml.includes('rel="canonical"'), "search/index.html keeps canonical");
    assert.deepEqual(jsonLDOf(assetsHtml), [], "unlisted page emits no BreadcrumbList");

    const configStub = await readFile(join(out, "config/index.html"), "utf8");
    assert.match(configStub, /<title>[^<]+ · Flash<\/title>/);

    const sitemap = await readFile(join(out, "sitemap.xml"), "utf8");
    assert.ok(sitemap.includes("<loc>https://aymericbeaumet.github.io/flash/</loc>"));
    assert.ok(
      sitemap.includes("<loc>https://aymericbeaumet.github.io/flash/alternatives/neru/</loc>"),
    );
    for (const excluded of ["/config/", "/404", "/search/", "/assets/"]) {
      assert.ok(!sitemap.includes(excluded), `sitemap.xml excludes ${excluded}`);
    }
    const robots = await readFile(join(out, "robots.txt"), "utf8");
    assert.ok(robots.includes("Sitemap: https://aymericbeaumet.github.io/flash/sitemap.xml"));

    assert.ok(built.includes("llms.txt"), "llms.txt is generated at site root");
    const llmsA = await readFile(join(out, "llms.txt"), "utf8");
    const llmsB = await readFile(join(other, "llms.txt"), "utf8");
    assert.equal(llmsA, llmsB, "llms.txt is deterministic across builds");
    assert.ok(llmsA.startsWith("# Flash\n"));
    const llmsUrls = Array.from(llmsA.matchAll(/\]\((https:\/\/[^)\s]+)\)/g), (m) => new URL(m[1]));
    assert.ok(
      llmsUrls.some(
        (url) =>
          url.hostname === "aymericbeaumet.github.io" &&
          url.pathname === "/flash/alternatives/neru/",
      ),
    );
    assert.ok(
      !llmsUrls.some((url) => url.pathname.startsWith("/flash/assets/")),
      "llms.txt excludes assets",
    );

    const preload =
      /<link rel="preload" as="fetch"[^>]* href="\/flash\/(_app\/nav-[\w-]{8}\.json)"/;
    const navigation = home.match(preload)?.[1];
    assert.ok(navigation && built.includes(navigation), "the page preloads its navigation");
    const index = JSON.parse(await readFile(join(out, navigation), "utf8")) as SiteIndex;
    assert.ok(
      index.pages.every((entry) => !("description" in entry)),
      "navigation asset stays free of per-page SEO descriptions",
    );
    assert.match(index.search.outline, /^_app\/search-outline-[\w-]{8}\.json$/);
    assert.match(index.search.text, /^_app\/search-text-[\w-]{8}\.json$/);
    const { bundle } = await loadDocs();
    assert.deepEqual(
      joinSections(
        JSON.parse(await readFile(join(out, index.search.outline), "utf8")),
        JSON.parse(await readFile(join(out, index.search.text), "utf8")),
      ),
      searchSections(bundle),
    );
    const rules = `<script type="speculationrules">${JSON.stringify(speculationRules("/flash"))}</script>`;
    const pages = built.filter((name) => name.endsWith(".html")).map((name) => join(out, name));
    assert.ok(pages.length > 50);
    let prepared = 0;
    const seenDescriptions = new Set<string>();
    for (const page of pages) {
      const html = await readFile(page, "utf8");
      // An alias is a stub that moves on; every other document is a page of the app.
      if (html.includes('<div id="app">')) {
        assert.ok(html.includes(rules), `${page} says which links to prepare`);
        assert.equal(titleOf(html).length, 1, `${page} has exactly one <title>`);
        const descriptions = metaContent(html, "name", "description");
        assert.equal(descriptions.length, 1, `${page} has exactly one meta description`);
        assert.deepEqual(
          metaContent(html, "property", "og:description"),
          descriptions,
          `${page} og:description matches meta description`,
        );
        assert.notEqual(
          descriptions[0],
          bundle.site.description,
          `${page} does not repeat the bare global tagline`,
        );
        seenDescriptions.add(descriptions[0]);
        jsonLDOf(html);
        prepared += 1;
      }
      for (const [, href] of html.matchAll(/<a\b[^>]*?\shref="([^"]*)"/g)) {
        assert.doesNotMatch(href, helpAddress, `${page} links ${href}`);
        if (!/^[a-z][a-z\d+.-]*:/i.test(href) && !href.startsWith("#"))
          assert.match(href, /^\/flash\//, `${page} links ${href}`);
      }
    }
    assert.equal(prepared, index.pages.length + 2, "every page, the search and the 404");
    assert.equal(seenDescriptions.size, prepared, "every app page has a unique meta description");
  } finally {
    for (const directory of [out, other, foreign])
      await rm(directory, { recursive: true, force: true });
  }
});

test("closing parentheses stay glued to short preceding inline elements without raw trailing spaces", () => {
  const { bundle } = fixture({
    "README.md": [
      "# Home",
      "",
      "## Heading with (`!cgpt `)",
      "",
      "Use (`!cgpt `), see ([link](foo.md)), or try (`foo`).",
      "",
      "Long code (`this-inline-code-span-is-longer-than-forty-characters `) stays wrappable.",
      "",
    ].join("\n"),
    "foo.md": "# Foo\n",
  });
  const rendered = render(bundle, local, "README.md");
  const spans = find(rendered.nodes, (node) => node.tag === "span" && node.attrs?.class === "nw");
  assert.equal(spans.length, 4, "heading and three paragraph closing parens wrap in span.nw");

  const codeInHeading = spans[0].children![0] as MdElement;
  assert.equal(codeInHeading.tag, "code");
  assert.deepEqual(codeInHeading.children, ["!cgpt\u00a0"]);
  assert.equal(spans[0].children![1], ")");

  const codeInPara = spans[1].children![0] as MdElement;
  assert.equal(codeInPara.tag, "code");
  assert.deepEqual(codeInPara.children, ["!cgpt\u00a0"]);
  assert.equal(spans[1].children![1], "),");

  const linkSpan = spans[2].children![0] as MdElement;
  assert.equal(linkSpan.tag, "a");
  assert.equal(linkSpan.attrs?.href, "/docs/foo");
  assert.equal(spans[2].children![1], "),");

  const dottedCode = spans[3].children![0] as MdElement;
  assert.equal(dottedCode.tag, "code");
  assert.deepEqual(dottedCode.children, ["foo"]);
  assert.equal(spans[3].children![1], ").");

  const longCode = find(
    rendered.nodes,
    (node) => node.tag === "code" && textOf([node]).startsWith("this-inline-code"),
  )[0];
  assert.equal(
    (longCode.children![0] as string).endsWith("\u00a0"),
    true,
    "even an unwrapped long code span keeps a non-breaking trailing space before )",
  );

  assert.equal(rendered.headings[0].title, "Heading with (!cgpt )");
  const paragraphs = find(rendered.nodes, (node) => node.tag === "p");
  assert.equal(textOf([paragraphs[0]]), "Use (!cgpt ), see (link), or try (foo).");
  assert.equal(
    searchSections(bundle).find((section) => section.path === "")?.text,
    "Use (!cgpt ), see (link), or try (foo). Long code (this-inline-code-span-is-longer-than-forty-characters ) stays wrappable.",
  );
});

test("optional YAML frontmatter is parsed, unquoted and stripped before Markdown rendering", () => {
  const sample = [
    "---",
    'title: "Custom: \\"Quoted\\" Title"',
    "description: 'It''s concise & fast.'",
    "plain: unquoted value",
    "---",
    "",
    "# Visible Heading",
    "",
    "Body prose.",
  ].join("\n");
  const parsed = parseFrontmatter(sample);
  assert.deepEqual(parsed.frontmatter, {
    title: 'Custom: "Quoted" Title',
    description: "It's concise & fast.",
    plain: "unquoted value",
  });
  assert.equal(parsed.body, "\n# Visible Heading\n\nBody prose.");

  const { bundle } = fixture({ "README.md": sample });
  const rendered = render(bundle, published, "README.md");
  assert.equal(rendered.title, "Visible Heading");
  assert.equal(find(rendered.nodes, (node) => node.tag === "hr").length, 0);
  assert.equal(find(rendered.nodes, (node) => node.tag === "h2").length, 0);
  assert.equal(textOf(rendered.nodes), "Body prose.");

  // Unclosed fences and thematic breaks stay plain Markdown.
  const unclosed = "---\ntitle: Missing close\n# Heading\n";
  assert.deepEqual(parseFrontmatter(unclosed), { frontmatter: {}, body: unclosed });
  const rule = "---\n\n# Heading\n\n---\n";
  assert.deepEqual(parseFrontmatter(rule), { frontmatter: {}, body: rule });

  // CRLF and empty blocks strip cleanly; mismatched quotes stay literal.
  assert.deepEqual(parseFrontmatter("---\r\ntitle: 'Mixed\"\r\n---\r\n# Hi"), {
    frontmatter: { title: "'Mixed\"" },
    body: "# Hi",
  });
  assert.deepEqual(parseFrontmatter("---\n---\n# Hi"), { frontmatter: {}, body: "# Hi" });

  // `llms.txt` is reserved at the site root.
  const reserved = fixture({ "README.md": "# Home\n" }, ["llms.txt"]).problems;
  assert.ok(
    reserved.some((problem) => problem.file === "llms.txt" && /reserves/.test(problem.message)),
  );
});

test("SEO title, description, FAQ, JSON-LD, breadcrumbs and llms.txt helpers are deterministic", () => {
  assert.equal(
    pageTitle({ path: "", title: "Overview", heading: "Your keyboard" }, "Flash"),
    "Flash for macOS — Keyboard Hints, Vim Mode, Tiling & Local Dictation",
  );
  assert.equal(
    pageTitle({ path: "", title: "Overview" }, "Flash", { title: "Override Title" }),
    "Override Title",
  );
  assert.equal(
    pageTitle({ path: "alternatives", title: "Overview", heading: "Alternatives" }, "Flash"),
    "macOS Alternatives Compared — Flash vs 100+ Tools",
  );
  assert.equal(
    pageTitle(
      { path: "alternatives/wispr-flow", title: "Wispr Flow", heading: "Flash and Wispr Flow" },
      "Flash",
    ),
    "Wispr Flow Alternative for macOS — Flash vs Wispr Flow",
  );
  assert.equal(
    pageTitle({ path: "hints", title: "Hints", heading: "Hints" }, "Flash"),
    "Hints · Flash",
  );
  assert.equal(
    pageTitle({ path: "using", title: "Using", heading: "Using Flash" }, "Flash"),
    "Using Flash",
  );
  assert.equal(
    pageTitle({ path: "flashlight", title: "flashlight", heading: "flashlight" }, "Flash"),
    "flashlight · Flash",
  );

  // Leading `Quick verdict:` blockquote wins over the paragraph after it.
  const verdictHtml =
    '<div class="article-body"><blockquote><p><strong>Quick verdict:</strong> Pick Flash for free&nbsp;local hints &amp; <code>&lt;leader&gt;m</code>, or &#39;Tool&#39; for sync.</p></blockquote><p>Later paragraph.</p></div>';
  assert.equal(
    extractDescription(verdictHtml),
    "Quick verdict: Pick Flash for free local hints & <leader>m, or 'Tool' for sync.",
  );

  // Eyebrows, admonition titles, tables, code blocks and non-verdict quotes are skipped.
  const articleHtml =
    '<header class="article-heading"><p class="eyebrow">Section</p></header>' +
    '<div class="article-body"><p><img src="/x.png" alt="x" /></p>' +
    "<blockquote><p>Epigraph</p></blockquote>" +
    '<div class="admonition note"><p class="admonition-title">Note</p></div>' +
    "<p>First real sentence runs cleanly past eighty characters so truncation stops right here. Second sentence pushes the total well past one hundred and fifty eight characters.</p></div>";
  assert.equal(
    extractDescription(articleHtml),
    "First real sentence runs cleanly past eighty characters so truncation stops right here.",
  );

  const midSentence = truncateDescription(
    "A single very long run-on clause without an early period that keeps describing Accessibility hints, window tiling, persistent normal mode, status bar templates, and plugins cleanly",
  );
  assert.ok(midSentence.length <= 158 && midSentence.endsWith("…"), midSentence);

  const faqHtml =
    '<h2 id="intro">Intro</h2><p><strong>Ignored?</strong> Outside FAQ.</p>' +
    '<h2 id="faq">FAQ<a class="heading-anchor" href="#faq">#</a></h2>' +
    "<p><strong>Not a question</strong> Skip.</p>" +
    "<p><strong>Is it <code>fast</code>?</strong> Yes &mdash; under 1&nbsp;ms.</p>" +
    '<h2 id="next">Next</h2><p><strong>Also ignored?</strong> After FAQ.</p>';
  assert.deepEqual(extractFAQ(faqHtml), [{ question: "Is it fast?", answer: "Yes — under 1 ms." }]);

  const { bundle } = fixture(
    {
      "README.md": "# Home\n\nHome body.\n",
      "alternatives/README.md": "# Alternatives\n\nAll tools.\n",
      "alternatives/neru.md": "# Flash and Neru\n\nNeru body.\n",
      "plugins.md": "# Plugins\n\nPlugin guide.\n",
      "plugins/sdk.md": "# SDK\n\nSDK body.\n",
      "ref.md": "# Ref\n\nRef body.\n",
      "secret.md": "# Secret\n\nUnlisted.\n",
    },
    [],
    [
      { title: "Overview", page: "README.md", aliases: ["reference"] },
      {
        title: "Alternatives",
        items: [
          { title: "Overview", page: "alternatives/README.md" },
          { title: "Hint tools", items: [{ title: "Neru", page: "alternatives/neru.md" }] },
        ],
      },
      { title: "Plugins", items: [{ title: "SDK", page: "plugins/sdk.md" }] },
      { title: "Using", items: [{ title: "Plugins", page: "plugins.md" }] },
      { title: "Reference", items: [{ title: "Ref", page: "ref.md" }] },
    ],
    ["secret.md"],
  );
  useSite(published);
  try {
    assert.equal(trailRoute(bundle, ["Alternatives", "Hint tools"], 0), "alternatives");
    assert.equal(trailRoute(bundle, ["Alternatives", "Hint tools"], 1), undefined);
    assert.equal(trailRoute(bundle, ["Plugins"], 0), "plugins");
    assert.equal(trailRoute(bundle, ["Reference"], 0), undefined, "aliases never link a trail");
    const neruPage = bundle.pages.find((entry) => entry.path === "alternatives/neru")!;
    assert.deepEqual(
      sharedCrumbs({ page: "docs", param: neruPage.path }, neruPage, undefined, bundle),
      [
        { label: "Alternatives", href: "/flash/alternatives/" },
        { label: "Hint tools" },
        { label: "Flash and Neru" },
      ],
    );
    const altIndex = bundle.pages.find((entry) => entry.path === "alternatives")!;
    assert.deepEqual(
      sharedCrumbs({ page: "docs", param: altIndex.path }, altIndex, undefined, bundle),
      [{ label: "Alternatives" }, { label: "Alternatives" }],
    );
  } finally {
    useSite(local);
  }

  const secret = bundle.pages.find((entry) => entry.path === "secret")!;
  assert.equal(pageJsonLD(bundle, published, secret, "Unlisted."), undefined);

  const llms = buildLlmsTxt(
    bundle,
    published,
    new Map([
      ["", "Home summary."],
      ["alternatives/neru", "Neru summary."],
    ]),
  );
  assert.ok(
    llms.includes("- [Neru](https://example.github.io/flash/alternatives/neru/): Neru summary."),
  );
  assert.ok(!llms.includes("secret"));
});

test("fenced TOML/shell blocks and inline code link recognized keys without altering text", async () => {
  const { bundle } = await loadDocs();
  const manual = new Manual(bundle, published);
  const toml = [
    "[mode.all.mappings]",
    '"cmd+ctrl+[" = ["flash", "mode", "normal"]',
    '"cmd+ctrl+i" = ["flash", "mode", "insert"]',
    "",
    "[hints]",
    "ocr_fallback = true",
    "",
    "[flashlight.bangs]",
    'jira = "https://example.com/{query}"',
    "",
    "[general]",
    "unknown_key = 1",
  ].join("\n");
  const sh = "flash window move --position=lefthalf";
  const md = [
    "# Demo",
    "",
    "```toml",
    toml,
    "```",
    "",
    "```sh",
    sh,
    "```",
    "",
    "See `[statusbar]`, `hints.ocr_fallback`, `:window move`, `mode visual`, and [`[hints]`](hints.md).",
    "",
    "## `[mode.all.mappings]`",
  ].join("\n");
  const rendered = renderUncached(md, manual.context("getting-started.md"));
  const pres = find(rendered.nodes, (node) => node.tag === "pre");
  assert.equal(textOf(pres[0].children!), toml);
  assert.equal(textOf(pres[1].children!), sh);

  const tomlLinks = new Map(
    find(pres[0].children!, (node) => node.tag === "a").map((a) => [
      textOf(a.children ?? []),
      a.attrs?.href,
    ]),
  );
  assert.equal(tomlLinks.get("[mode.all.mappings]"), "/flash/modes/#which-keys-a-mode-reads");
  assert.equal(tomlLinks.get('"cmd+ctrl+["'), "/flash/mappings/#modifier-chords");
  assert.equal(tomlLinks.get('"cmd+ctrl+i"'), "/flash/mappings/#modifier-chords");
  assert.equal(tomlLinks.get('"mode"'), "/flash/modes/");
  assert.equal(tomlLinks.get('"normal"'), "/flash/normal-mode/");
  assert.equal(tomlLinks.get('"insert"'), "/flash/insert-mode/");
  assert.equal(tomlLinks.get("[hints]"), "/flash/hints/");
  assert.match(tomlLinks.get("ocr_fallback") ?? "", /config\.default\.toml#L\d+$/);
  assert.equal(tomlLinks.has("jira"), false, "user-chosen bang name stays unlinked");
  assert.equal(tomlLinks.has("[general]"), false, "unknown section stays unlinked");
  assert.equal(tomlLinks.has("unknown_key"), false, "key under unknown section stays unlinked");

  const shLinks = new Map(
    find(pres[1].children!, (node) => node.tag === "a").map((a) => [
      textOf(a.children ?? []),
      a.attrs?.href,
    ]),
  );
  assert.equal(shLinks.get("window"), "/flash/windows/");
  assert.equal(shLinks.get("move"), "/flash/windows/#place-the-focused-window");

  const para = find(rendered.nodes, (node) => node.tag === "p")[0];
  const inlineLinks = new Map(
    find(para.children!, (node) => node.tag === "a").map((a) => [
      textOf(a.children ?? []),
      a.attrs?.href,
    ]),
  );
  assert.equal(inlineLinks.get("[statusbar]"), "/flash/statusbar/");
  assert.match(inlineLinks.get("hints.ocr_fallback") ?? "", /config\.default\.toml#L\d+$/);
  assert.equal(inlineLinks.get(":window move"), "/flash/windows/#place-the-focused-window");
  assert.equal(inlineLinks.get("mode visual"), "/flash/visual-mode/");
  assert.equal(inlineLinks.get("[hints]"), "/flash/hints/");
  // No nested <a> inside <a> or auto-linked <code> inside headings.
  const nested = find(
    rendered.nodes,
    (node) =>
      node.tag === "a" && find(node.children ?? [], (child) => child.tag === "a").length > 0,
  );
  assert.deepEqual(nested, []);
  const h2 = find(rendered.nodes, (node) => node.tag === "h2")[0];
  assert.deepEqual(
    find(h2.children ?? [], (node) => node.tag === "a" && node.attrs?.class !== "heading-anchor"),
    [],
  );
});

test("manual pages have no stray prose backticks or padded inline code spans", async () => {
  const { bundle } = await loadDocs();
  const manual = new Manual(bundle, published);
  const issues: string[] = [];
  const walk = (file: string, nodes: MdNode[], inPre: boolean, inCode: boolean) => {
    for (const node of nodes) {
      if (typeof node === "string") {
        if (!inPre && !inCode && node.includes("`")) {
          issues.push(
            `${file}: stray prose backtick in ${JSON.stringify(node.trim().slice(0, 60))}`,
          );
        }
        continue;
      }
      const nextPre = inPre || node.tag === "pre";
      const nextCode = inCode || node.tag === "code";
      if (!inPre && node.tag === "code") {
        const raw = (node.children ?? []).map((c) => (typeof c === "string" ? c : "")).join("");
        if (raw.trim() !== "" && (/^\s/.test(raw) || /\s$/.test(raw))) {
          issues.push(`${file}: padded inline code ${JSON.stringify(raw)}`);
        }
      }
      walk(file, node.children ?? [], nextPre, nextCode);
    }
  };
  for (const page of bundle.pages) {
    walk(page.file, renderUncached(page.markdown, manual.context(page.file)).nodes, false, false);
  }
  assert.deepEqual(issues, [], issues.join("\n"));
});
