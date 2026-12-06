<script lang="ts">
  import DocsLayout from "./lib/DocsLayout.svelte";
  import DocsNav from "./lib/DocsNav.svelte";
  import DocsNotice from "./lib/DocsNotice.svelte";
  import type { ManualIndex } from "./lib/docsite";
  import Icon from "./lib/Icon.svelte";
  import { router } from "./lib/router.svelte";
  import { paths } from "./lib/routes";
  import { manualEntries } from "./lib/search";
  import { sharedCrumbs, type Section } from "./lib/shell";
  import Shell from "./Shell.svelte";
  import { island } from "./site/island";
  import { preparePage } from "./site/navigation";
  import { siteSearch } from "./site/search.svelte";

  /**
   * The published site: the manual alone, a page per document, in the shell's
   * single sidebar. A page ships its article as HTML; this app draws what
   * surrounds it from the navigation every page shares. Nothing here reads a
   * resident.
   */
  let { manual }: { manual: ManualIndex } = $props();

  /** Keyboard jump shortcuts (`g <key>`) for the site's core landmarks. */
  const sections: Section[] = [
    { id: "home", href: paths.docs(), label: "Overview", group: "Navigation", key: "h" },
    {
      id: "getting-started",
      href: paths.docs("getting-started"),
      label: "Getting started",
      group: "Navigation",
      key: "s",
    },
    {
      id: "modes",
      href: paths.docs("modes"),
      label: "Modes",
      group: "Navigation",
      key: "m",
    },
    {
      id: "configuration",
      href: paths.docs("configuration"),
      label: "Configuration",
      group: "Navigation",
      key: "c",
    },
    {
      id: "alternatives",
      href: paths.docs("alternatives"),
      label: "Alternatives",
      group: "Navigation",
      key: "a",
    },
  ];
  /** What this document was rendered as: a page, whose article it holds, the search or the not-found page. */
  const served = router.route;
  const held = $derived(served.page === "docs" ? manual.page(served.param) : undefined);
  const route = $derived(router.route);
  const currentPage = $derived(route.page === "docs" ? manual.page(route.param) : undefined);
  const crumbs = $derived(sharedCrumbs(route, currentPage, undefined, manual) ?? []);
  /** Preserves the server-rendered `<title>` (including frontmatter overrides) outside search. */
  const initialTitle = typeof document === "undefined" ? "" : document.title;
  /** The footer names where the site's source lives. */
  const host = $derived({
    icon: "github",
    label: manual.site.repository_name,
    href: manual.site.repository,
  });
  const index = $derived({ entries: manualEntries(siteSearch.sections ?? []) });
  /** The pages `[` and `]` lead to. */
  const neighbours = $derived.by(() => {
    if (!currentPage) return undefined;
    const { previous, next } = manual.neighbours(currentPage.path);
    return {
      previous: previous && paths.docs(previous.path),
      next: next && paths.docs(next.path),
    };
  });
  /**
   * Where the page shown lives, when this document holds another's article
   * or none: an alias in another spelling, or a history entry of an earlier
   * document. The not-found document at a page's own address stays, rather
   * than load itself again.
   */
  const elsewhere = $derived.by(() => {
    if (!currentPage || currentPage === held) return undefined;
    const target = paths.docs(currentPage.path);
    return served.page === "not-found" && location.pathname === target ? undefined : target;
  });

  $effect(() => {
    if (!elsewhere) return;
    if (location.pathname === elsewhere) location.reload();
    else location.replace(elsewhere + location.hash);
  });
  $effect(() => {
    if (route.page === "search") {
      document.title = route.param
        ? `Search: “${route.param}” · ${manual.site.name}`
        : `Search · ${manual.site.name}`;
    } else if (initialTitle) {
      document.title = initialTitle;
    }
  });
</script>

{#snippet sidebar()}<DocsNav index={manual} active={currentPage?.path} />{/snippet}

{#snippet status()}<a
    href={manual.site.repository}
    class="connection repository"
    target="_blank"
    rel="noopener noreferrer"
    aria-label="Flash on GitHub"
    title="Flash on GitHub"><Icon name="github" size={17} /></a
  >{/snippet}

{#snippet page()}<DocsLayout island={currentPage && currentPage === held ? island : undefined}
    ><DocsNotice param={route.param} waiting={!!elsewhere} /></DocsLayout
  >{/snippet}

{#snippet shortcutNotes()}
  <p class="muted">Shortcuts pause while you type in a field.</p>
{/snippet}

<Shell
  {sections}
  home={{ href: paths.docs(), label: "Flash home" }}
  {crumbs}
  {index}
  searchLabel="Search the documentation"
  searchPlaceholder="Search the docs…"
  searchHint="Type a feature, command or setting. Every word must match."
  searchStage={siteSearch.stage}
  onsearch={() => void siteSearch.load()}
  {neighbours}
  prepare={preparePage}
  lost="This address is not part of the Flash documentation. Start from the overview, or search above."
  {host}
  {sidebar}
  {status}
  {page}
  {shortcutNotes}
/>
