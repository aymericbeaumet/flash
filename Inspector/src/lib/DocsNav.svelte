<script lang="ts">
  import type { ManualIndex, NavNode } from "./docsite";
  import { paths } from "./routes";
  import type { DocTopic } from "./types";

  /**
   * The documentation tree inside the shell's one sidebar, shared by the
   * published site and the resident's help. Nested groups fold into native
   * `<details>` disclosures that work without JavaScript and open for the
   * active page.
   */
  let {
    index,
    guides = [],
    active,
  }: {
    index: ManualIndex | null;
    guides?: DocTopic[];
    active?: string;
  } = $props();

  type Link = { name: string; title: string; href: string };
  type SubGroup = { title?: string; links: Link[] };
  type Group = {
    title: string;
    count: number;
    open: boolean;
    subgroups: SubGroup[];
  };
  type Section = { title?: string; items: (Link | Group)[] };

  let nav = $state<HTMLElement>();

  const isGroup = (entry: Link | Group): entry is Group => "subgroups" in entry;

  function collect(nodes: NavNode[]): {
    subgroups: SubGroup[];
    count: number;
    open: boolean;
  } {
    const subgroups: SubGroup[] = [];
    let count = 0;
    let open = false;
    for (const node of nodes) {
      if (node.items) {
        const inner = collect(node.items);
        if (!inner.count) continue;
        count += inner.count;
        open ||= inner.open;
        if (inner.subgroups[0]?.title === undefined)
          subgroups.push({ ...inner.subgroups.shift()!, title: node.title });
        else subgroups.push({ title: node.title, links: [] });
        subgroups.push(...inner.subgroups);
      } else {
        const path = node.path ?? "";
        count += 1;
        if (path === active) open = true;
        const link: Link = { name: path, title: node.title, href: paths.docs(path) };
        const tail = subgroups[subgroups.length - 1];
        if (tail && tail.title === undefined) tail.links.push(link);
        else subgroups.push({ links: [link] });
      }
    }
    return { subgroups, count, open };
  }

  const sections = $derived.by((): Section[] => {
    if (!index) return [];
    const out: Section[] = [];
    for (const node of index.nav) {
      if (!node.items) {
        const link: Link = {
          name: node.path ?? "",
          title: node.title,
          href: paths.docs(node.path),
        };
        const tail = out[out.length - 1];
        if (tail && tail.title === undefined) tail.items.push(link);
        else out.push({ items: [link] });
        continue;
      }
      const items = node.items.map((child): Link | Group =>
        child.items
          ? { title: child.title, ...collect(child.items) }
          : { name: child.path ?? "", title: child.title, href: paths.docs(child.path) },
      );
      if (items.length) out.push({ title: node.title, items });
    }
    const known = index;
    const listed = guides.filter((doc) => !known.page(doc.name));
    if (listed.length)
      out.push({
        title: "Plugin guides",
        items: listed.map((doc) => ({
          name: doc.name,
          title: doc.title,
          href: paths.docs(doc.name),
        })),
      });
    return out;
  });

  // Keep the active page visible inside the sidebar when landing on a deep route.
  $effect(() => {
    void active;
    nav?.querySelector("a.active")?.scrollIntoView({ block: "nearest" });
  });
</script>

<nav class="docs-nav" aria-label="Documentation" bind:this={nav}>
  {#if !index}<p class="muted">Loading documentation…</p>{/if}
  {#each sections as section}<section
      >{#if section.title}<h2>{section.title}</h2
        >{/if}{#each section.items as entry}{#if isGroup(entry)}<details open={entry.open}
            ><summary>{entry.title}<i>{entry.count}</i></summary><div
              >{#each entry.subgroups as sub}{#if sub.title}<h3>{sub.title}</h3
                  >{/if}{#each sub.links as link}<a
                    class:active={link.name === active}
                    href={link.href}
                    aria-current={link.name === active ? "page" : undefined}>{link.title}</a
                  >{/each}{/each}</div
            ></details
          >{:else}<a
            class:active={entry.name === active}
            href={entry.href}
            aria-current={entry.name === active ? "page" : undefined}>{entry.title}</a
          >{/if}{/each}</section
    >{/each}
</nav>

<style>
  /* Scoped under `.docs-nav` so prerendered pages carry no per-link classes. */
  :global {
    .docs-nav {
      display: flex;
      flex-direction: column;
      p {
        padding: 8px 10px;
        font-size: 13px;
      }
      section + section {
        margin-top: 14px;
        padding-top: 16px;
        border-top: 1px solid var(--border-soft);
      }
      section:last-child {
        padding-bottom: 4px;
      }
      section:not(:has(h2)) > a {
        font-weight: 560;
      }
      /* Level 1: brass section eyebrows. */
      h2 {
        padding: 0 10px;
        margin-bottom: 6px;
        font: 600 12px var(--mono);
        letter-spacing: 0.14em;
        text-transform: uppercase;
        color: var(--accent-dim);
      }
      /* Level 3: subordinate sentence-case subgroup headings inside collapsible groups. */
      h3 {
        padding: 4px 10px 2px;
        margin: 2px 0;
        font: 600 12px/1.35 var(--sans);
        letter-spacing: 0.01em;
        color: var(--steel);
      }
      h3:not(:first-child) {
        margin-top: 10px;
        padding-top: 8px;
        border-top: 1px dashed var(--border-soft);
      }
      a,
      summary {
        display: flex;
        align-items: center;
        gap: 8px;
        min-height: 36px;
        padding: 6px 10px;
        margin: 1px 0;
        border-radius: 5px;
        color: var(--muted);
        font-size: 13px;
        font-weight: 480;
        line-height: 1.35;
        text-decoration: none;
        white-space: normal;
        overflow-wrap: break-word;
        transition:
          background-color 0.12s,
          color 0.12s;
      }
      a:hover,
      summary:hover {
        background: var(--raised);
        color: var(--text);
        text-decoration: none;
      }
      a.active {
        background: linear-gradient(90deg, var(--accent-soft), var(--raised) 65%);
        color: var(--accent-strong);
        font-weight: 600;
        box-shadow:
          inset 2.5px 0 0 var(--accent),
          var(--engrave);
      }
      /* Level 2: collapsible groups with chevron and count pill. */
      summary {
        cursor: pointer;
        list-style: none;
        user-select: none;
        font-weight: 520;
        margin: 2px 0;
      }
      summary::-webkit-details-marker {
        display: none;
      }
      summary::before {
        content: "";
        flex: none;
        width: 5px;
        height: 5px;
        margin-left: 1px;
        border-right: 1.5px solid var(--faint);
        border-bottom: 1.5px solid var(--faint);
        transform: rotate(-45deg);
        transition:
          transform 0.14s ease,
          border-color 0.14s ease;
      }
      summary:hover::before {
        border-color: var(--muted);
      }
      details[open] > summary {
        color: var(--text);
        background: var(--panel);
      }
      details[open] > summary:hover {
        background: var(--raised);
      }
      details[open] > summary::before {
        transform: rotate(45deg);
        border-color: var(--accent);
      }
      summary i {
        flex: none;
        margin-left: auto;
        padding: 0 6px;
        border-radius: 999px;
        background: var(--inset);
        border: 1px solid var(--border-soft);
        font: 500 12px/1.55 var(--mono);
        color: var(--faint);
        font-variant-numeric: tabular-nums;
      }
      details[open] > summary i {
        color: var(--muted);
        border-color: var(--border);
      }
      details > div {
        margin: 4px 0 8px 13px;
        padding: 2px 0 2px 10px;
        border-left: 1.5px solid var(--border);
      }
      details:has(a.active) > div {
        border-left-color: var(--accent-dim);
      }
    }
  }
</style>
