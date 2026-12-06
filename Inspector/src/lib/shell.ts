import type { DocsIndex, NavNode, PageEntry } from "./docsite.ts";
import { paths, site, type Route } from "./routes.ts";
import type { DocTopic } from "./types.ts";

/** A page of the sidebar, which `g <key>` goes to. */
export interface Section {
  /** The page's route name, and its icon's. */
  id: string;
  href: string;
  label: string;
  group: string;
  key: string;
  /** False keeps the `g <key>` shortcut without repeating a link in the sidebar list. */
  listed?: boolean;
}

/** A step of the path in the top bar: every crumb but the last is a link. */
export interface Crumb {
  label: string;
  href?: string;
}

/** Route path of the navigation group at `trail[depth]`, when it has an index page. */
export function trailRoute(
  index: Pick<DocsIndex, "nav" | "pages">,
  trail: readonly string[],
  depth: number,
): string | undefined {
  let nodes: NavNode[] = index.nav;
  let group: NavNode | undefined;
  for (let i = 0; i <= depth; i += 1) {
    group = nodes.find((node) => node.items && node.title === trail[i]);
    if (!group?.items) return undefined;
    nodes = group.items;
  }
  const heading = group!.title.toLowerCase();
  const own = nodes.find(
    (node) =>
      node.path !== undefined &&
      (node.title === "Overview" || node.title.toLowerCase() === heading),
  );
  if (own?.path !== undefined) return own.path;
  const slug = heading.replace(/\s+/g, "-");
  return index.pages.find((page) => page.path === slug)?.path;
}

/**
 * The path to a page the help and the published site both have: search, a
 * missing address, and the manual, where a plugin's `guide` sits at a path
 * the manual leaves free. Undefined on a page of the help alone.
 */
export function sharedCrumbs(
  route: Route,
  page: PageEntry | undefined,
  guide?: DocTopic,
  index?: Pick<DocsIndex, "nav" | "pages">,
): Crumb[] | undefined {
  if (route.page === "search")
    return [{ label: "Search" }, ...(route.param ? [{ label: `“${route.param}”` }] : [])];
  if (route.page === "not-found") return [{ label: "Page not found" }];
  if (route.page !== "docs") return undefined;
  const isPublic = site.links.mode === "public";
  // The published site's home page needs no breadcrumb; inner pages lead with their section.
  if (isPublic && !page?.path && !route.param) return [];
  const list: Crumb[] = isPublic ? [] : [{ label: "Documentation", href: paths.docs() }];
  if (page?.path) {
    list.push(
      ...page.trail.map((label, depth): Crumb => {
        const target = index ? trailRoute(index, page.trail, depth) : undefined;
        return target !== undefined && target !== page.path
          ? { label, href: paths.docs(target) }
          : { label };
      }),
      { label: page.heading ?? page.title },
    );
  } else if (guide) list.push({ label: "Plugin guides" }, { label: guide.title });
  else if (route.param && !page) list.push({ label: route.param });
  return list;
}
