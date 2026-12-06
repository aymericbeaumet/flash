<script lang="ts">
  import type { Snippet } from "svelte";
  import type { Attachment } from "svelte/attachments";

  /**
   * The documentation reading surface: centered article beside its in-page
   * outline. Navigation lives in the shell's single sidebar (`DocsNav.svelte`),
   * never in a second column here. The resident's help renders `Article` into
   * the reading area; a published page already holds its article there as HTML,
   * which `island` adopts instead. The reading area's styles are the article's
   * too, by name, so they reach an article this component did not render.
   */
  let {
    island,
    children,
  }: {
    /** Takes the reading area as the page shipped it, in place of `children`. */
    island?: Attachment<HTMLElement>;
    children?: Snippet;
  } = $props();
</script>

{#if island}<div class="reading-area" {@attach island}></div>{:else}<div class="reading-area"
    >{@render children?.()}</div
  >{/if}

<style>
  /*
   * Scoped under `.reading-area` as global rules: a published page ships its
   * article as plain HTML without component hashes, and keeping the block
   * unscoped avoids repeating a hash on every selector.
   */
  :global {
    .reading-area {
      display: flex;
      align-items: flex-start;
      justify-content: center;
      gap: 40px;
      padding: 32px 40px 64px;
      min-width: 0;
      article {
        flex: 1;
        width: 100%;
        min-width: 0;
        max-width: 760px;
      }
      article.landing {
        max-width: 840px;
      }
      /* Landing hero: engraved brass-accented instrument panel. */
      .landing-hero {
        display: grid;
        grid-template-columns: minmax(0, 1fr) 208px;
        gap: 28px;
        align-items: center;
        padding: 28px 30px;
        margin-bottom: 34px;
        border: 1px solid var(--border);
        border-radius: 8px;
        background:
          radial-gradient(460px 280px at 88% 18%, rgba(212, 171, 95, 0.08), transparent 72%),
          var(--panel);
        box-shadow: var(--engrave);
        position: relative;
        min-width: 0;
      }
      .landing-hero::before {
        content: "";
        position: absolute;
        left: 28px;
        top: -1px;
        width: 72px;
        height: 2px;
        background: var(--accent);
      }
      .hero-copy {
        min-width: 0;
        display: flex;
        flex-direction: column;
        gap: 14px;
      }
      .landing-hero .eyebrow {
        display: inline-flex;
        align-items: center;
        gap: 9px;
      }
      .landing-hero h1 {
        font-size: 36px;
        line-height: 1.12;
        letter-spacing: -0.025em;
        font-weight: 680;
        display: flex;
        align-items: center;
        gap: 12px;
        flex-wrap: wrap;
      }
      .hero-lede {
        font-size: 15px;
        line-height: 1.65;
        color: #cfc6b4;
        max-width: 56ch;
      }
      .hero-install {
        display: flex;
        align-items: center;
        gap: 10px;
        min-width: 0;
        padding: 6px 8px 6px 14px;
        border: 1px solid var(--border);
        border-left: 2px solid var(--accent);
        border-radius: 6px;
        background: var(--inset);
        box-shadow: var(--well);
      }
      .hero-install code {
        flex: 1;
        min-width: 0;
        overflow: auto;
        white-space: nowrap;
        font-size: 13px;
      }
      .hero-install code span {
        color: var(--faint);
        margin-right: 7px;
        user-select: none;
      }
      .copy-install {
        flex: none;
        min-height: 28px;
        padding: 2px 11px;
        font-size: 12px;
        color: var(--muted);
      }
      .copy-install:hover {
        color: var(--accent);
        border-color: var(--accent-dim);
      }
      .hero-actions {
        display: flex;
        flex-wrap: wrap;
        gap: 10px;
        margin-top: 2px;
      }
      .hero-actions a {
        display: inline-flex;
        align-items: center;
        gap: 7px;
        min-height: 36px;
        padding: 6px 15px;
        border-radius: 5px;
        font-size: 13px;
        font-weight: 500;
        background: var(--raised);
        color: var(--text);
        border: 1px solid var(--border-strong);
        box-shadow: var(--engrave);
        text-decoration: none;
      }
      .hero-actions a:hover {
        border-color: var(--accent-dim);
        color: var(--accent-strong);
        text-decoration: none;
      }
      .hero-actions a.primary {
        background: var(--accent);
        border-color: var(--accent);
        color: #0e1115;
        font-weight: 600;
        box-shadow: none;
      }
      .hero-actions a.primary:hover {
        background: var(--accent-strong);
        border-color: var(--accent-strong);
        color: #0e1115;
      }
      .landing-hero figure {
        margin: 0;
        display: flex;
        flex-direction: column;
        align-items: center;
        gap: 10px;
      }
      .landing-hero figure img {
        display: block;
        width: 100%;
        max-width: 208px;
        height: auto;
        border-radius: 10px;
        border: 1px solid var(--border-strong);
        box-shadow: 0 14px 36px rgba(0, 0, 0, 0.48);
      }
      .landing-hero figcaption {
        font-size: 12px;
        line-height: 1.45;
        color: var(--muted);
        text-align: center;
      }
      /* Capability grid on the landing page: semantic Markdown list styled as cards. */
      .landing :is(.article-body, .markdown) > h2:first-child {
        margin-top: 0;
      }
      .landing :is(.article-body, .markdown) > ul:first-of-type {
        display: grid;
        grid-template-columns: repeat(2, minmax(0, 1fr));
        gap: 12px;
        list-style: none;
        padding: 0;
        margin: 16px 0 28px;
      }
      .landing :is(.article-body, .markdown) > ul:first-of-type > li {
        margin: 0;
        padding: 15px 17px;
        border: 1px solid var(--border);
        border-radius: 6px;
        background: var(--panel);
        box-shadow: var(--engrave);
        font-size: 14px;
        line-height: 1.6;
      }
      .landing :is(.article-body, .markdown) > ul:first-of-type > li > strong:first-child {
        display: block;
        margin-bottom: 5px;
        font-size: 15px;
        line-height: 1.35;
      }
      .article-heading {
        position: relative;
        padding-bottom: 20px;
        margin-bottom: 26px;
        border-bottom: 1px solid var(--border);
      }
      .article-heading::after {
        content: "";
        position: absolute;
        left: 0;
        bottom: -1px;
        width: 48px;
        height: 1px;
        background: var(--accent);
      }
      .article-heading .eyebrow {
        margin-bottom: 12px;
      }
      .article-heading .eyebrow a {
        color: inherit;
      }
      .article-heading h1 {
        font-size: 32px;
        letter-spacing: -0.02em;
        display: flex;
        align-items: center;
        gap: 12px;
        flex-wrap: wrap;
      }
      .summary {
        font-size: 16px;
        color: var(--muted);
        margin-top: 12px;
        line-height: 1.65;
      }
      .article-meta {
        display: flex;
        align-items: center;
        flex-wrap: wrap;
        gap: 10px;
        margin-top: 14px;
        color: var(--muted);
        font-size: 12px;
        min-height: 36px;
      }
      .help-copy {
        border: 0;
        background: none;
        padding: 0;
        min-height: 36px;
        max-width: 100%;
        display: inline-flex;
        align-items: center;
        gap: 6px;
        color: var(--muted);
        font-size: 12px;
        text-align: left;
        box-shadow: none;
      }
      .help-copy:hover {
        background: none;
        color: var(--accent);
      }
      .article-meta code {
        font-size: 12px;
        overflow-wrap: anywhere;
      }
      .toc-inline {
        display: none;
        margin-bottom: 22px;
        border: 1px solid var(--border);
        border-radius: 6px;
        padding: 8px 14px;
        background: var(--panel);
      }
      .toc-inline summary {
        cursor: pointer;
        font-weight: 600;
        font-size: 13px;
        min-height: 32px;
        display: flex;
        align-items: center;
      }
      .toc-inline nav {
        display: flex;
        flex-direction: column;
        padding-top: 6px;
      }
      .toc-inline nav a {
        padding: 6px 0;
        min-height: 36px;
        display: flex;
        align-items: center;
        font-size: 14px;
      }
      .toc-inline nav a.subheading {
        padding-left: 14px;
      }
      .article-body {
        font-size: 15px;
        line-height: 1.78;
        color: #d9d1c0;
        overflow-wrap: break-word;
      }
      .article-body h2,
      .article-body h3,
      .article-body h4 {
        color: var(--text);
        scroll-margin-top: 24px;
      }
      .article-body .heading-anchor {
        margin-left: 8px;
        color: var(--accent-dim);
        text-decoration: none;
        font-weight: 400;
        opacity: 0;
      }
      .article-body :is(h2, h3, h4):hover .heading-anchor,
      .article-body .heading-anchor:focus-visible {
        opacity: 1;
      }
      @media (hover: none) {
        .article-body .heading-anchor {
          opacity: 0.7;
        }
      }
      .article-body h2 {
        margin: 44px 0 14px;
        font-size: 22px;
        padding-bottom: 6px;
        border-bottom: 1px solid var(--border-soft);
      }
      .article-body h3 {
        margin: 32px 0 10px;
        font-size: 17px;
      }
      .article-body h4 {
        margin: 24px 0 8px;
        font-size: 15px;
      }
      .article-body p {
        margin: 18px 0;
      }
      .article-body strong {
        color: var(--text);
      }
      .article-body ul,
      .article-body ol {
        padding-left: 24px;
        margin: 16px 0 22px;
      }
      .article-body li {
        margin: 7px 0;
      }
      .article-body li::marker {
        color: var(--accent-dim);
      }
      .article-body li.task {
        list-style: none;
        margin-left: -20px;
      }
      .article-body code {
        background: var(--raised);
        border: 1px solid var(--border-soft);
        padding: 1px 5px;
        border-radius: 4px;
        color: var(--code);
        font-size: 0.86em;
        overflow-wrap: break-word;
      }
      .article-body pre {
        position: relative;
        background: var(--inset);
        border: 1px solid var(--border-soft);
        border-left: 2px solid var(--accent-dim);
        box-shadow: var(--well);
        border-radius: 5px;
        padding: 16px 18px;
        margin: 22px 0;
        color: var(--code);
        max-width: 100%;
      }
      .article-body pre code {
        background: none;
        border: 0;
        padding: 0;
        border-radius: 0;
        font-size: 13px;
        overflow-wrap: normal;
      }
      .article-body pre a {
        text-decoration-style: dotted;
        text-decoration-color: color-mix(in srgb, currentColor 38%, transparent);
      }
      .article-body pre a:not([class]) {
        color: inherit;
      }
      .article-body pre a:hover,
      .article-body pre a:focus-visible {
        text-decoration-style: solid;
        text-decoration-color: currentColor;
      }
      /* Code: comments recede, strings take verdigris, keys and tables brass. */
      .article-body .tok-comment {
        color: var(--faint);
        font-style: italic;
      }
      .article-body .tok-string {
        color: var(--verdigris);
      }
      .article-body .tok-number {
        color: var(--copper);
      }
      .article-body .tok-keyword {
        color: var(--steel);
      }
      .article-body .tok-key {
        color: var(--accent);
      }
      .article-body .tok-section {
        color: var(--accent-strong);
        font-weight: 600;
      }
      .article-body .tok-variable {
        color: var(--amber);
      }
      .article-body .tok-flag {
        color: var(--steel);
      }
      .article-body .tok-function {
        color: var(--accent);
      }
      .article-body .tok-type {
        color: var(--steel);
      }
      .article-body .copy-code {
        position: absolute;
        top: 8px;
        right: 8px;
        min-height: 28px;
        padding: 2px 10px;
        font: 12px var(--sans);
        opacity: 0.85;
      }
      .article-body .copy-code:hover,
      .article-body .copy-code:focus-visible {
        opacity: 1;
      }
      .article-body table {
        display: block;
        max-width: 100%;
        overflow: auto;
        border-collapse: collapse;
        font-size: 13px;
        margin: 22px 0;
      }
      .article-body th {
        text-align: left;
        font: 500 12px var(--mono);
        letter-spacing: 0.06em;
        text-transform: uppercase;
        background: var(--raised);
        color: var(--muted);
      }
      .article-body th,
      .article-body td {
        padding: 8px 12px;
        border: 1px solid var(--border);
        min-width: 90px;
        overflow-wrap: break-word;
      }
      .article-body .align-center {
        text-align: center;
      }
      .article-body .align-right {
        text-align: right;
      }
      .article-body blockquote {
        margin: 22px 0;
        padding: 4px 18px;
        border-left: 2px solid var(--verdigris);
        background: var(--verdigris-soft);
        color: var(--text);
        border-radius: 0 5px 5px 0;
      }
      /* Admonitions: a hairline panel with a brass rule, amber or oxide for caution. */
      .article-body .admonition {
        margin: 22px 0;
        padding: 4px 18px;
        border: 1px solid var(--border-soft);
        border-left: 2px solid var(--accent);
        background: var(--panel);
        border-radius: 0 5px 5px 0;
      }
      .article-body .admonition-title {
        margin: 10px 0 4px;
        font: 600 12px var(--mono);
        letter-spacing: 0.1em;
        text-transform: uppercase;
        color: var(--accent);
      }
      .article-body :is(.admonition.tip, .admonition.success, .admonition.info) {
        border-left-color: var(--verdigris);
      }
      .article-body :is(.admonition.tip, .admonition.success, .admonition.info) .admonition-title {
        color: var(--verdigris);
      }
      .article-body :is(.admonition.warning, .admonition.caution, .admonition.attention) {
        border-left-color: var(--amber);
      }
      .article-body
        :is(.admonition.warning, .admonition.caution, .admonition.attention)
        .admonition-title {
        color: var(--amber);
      }
      .article-body
        :is(.admonition.danger, .admonition.error, .admonition.failure, .admonition.bug) {
        border-left-color: var(--danger);
      }
      .article-body
        :is(.admonition.danger, .admonition.error, .admonition.failure, .admonition.bug)
        .admonition-title {
        color: var(--danger);
      }
      .article-body img {
        max-width: 100%;
        height: auto;
        border: 1px solid var(--border-soft);
        border-radius: 5px;
      }
      .article-body details {
        padding: 10px 14px;
        border: 1px solid var(--border);
        border-radius: 5px;
        margin: 14px 0;
        background: var(--panel);
      }
      .article-body summary {
        cursor: pointer;
        color: var(--accent);
        font-weight: 500;
      }
      .article-body hr {
        border: 0;
        border-top: 1px solid var(--border);
        margin: 30px 0;
      }
      .article-body a {
        text-decoration: underline;
        text-decoration-color: var(--accent-dim);
        text-underline-offset: 3px;
      }
      .article-body a[data-external]::after {
        content: "\00a0↗";
        font-size: 0.8em;
        color: var(--muted);
      }
      .article-body .nw {
        white-space: nowrap;
      }
      /* A live view of Flash's local browser help, rendered cleanly as text on the web. */
      .article-body .live-link {
        color: var(--text);
        font-weight: 500;
      }
      .article-body kbd {
        font-size: 12px;
      }
      .article-footer {
        display: grid;
        grid-template-columns: 1fr 1fr;
        gap: 12px;
        padding-top: 20px;
        margin-top: 34px;
        border-top: 1px solid var(--border);
      }
      .article-footer a {
        display: flex;
        flex-direction: column;
        gap: 3px;
        padding: 12px 14px;
        border: 1px solid var(--border);
        border-radius: 6px;
        background: var(--panel);
        box-shadow: var(--engrave);
        color: var(--text);
        font-size: 14px;
        font-weight: 500;
        min-height: 44px;
      }
      .article-footer a:hover {
        border-color: var(--accent-dim);
        text-decoration: none;
        color: var(--text);
      }
      .article-footer .next {
        text-align: right;
        align-items: flex-end;
        grid-column: 2;
      }
      .toc {
        width: 190px;
        flex-shrink: 0;
        position: sticky;
        top: 24px;
        font-size: 12px;
        padding-top: 4px;
      }
      .toc .eyebrow {
        margin-bottom: 10px;
      }
      .toc nav {
        border-left: 1px solid var(--border);
        padding-left: 11px;
        max-height: 55vh;
        overflow: auto;
        margin-bottom: 20px;
      }
      .toc nav a {
        display: flex;
        align-items: center;
        padding: 4px 0;
        font-size: 12px;
        min-height: 30px;
        color: var(--muted);
        line-height: 1.4;
        margin-left: -12px;
        padding-left: 11px;
        border-left: 2px solid transparent;
      }
      .toc nav a:hover {
        color: var(--accent);
        text-decoration: none;
      }
      .toc nav a.current {
        color: var(--accent);
        border-left-color: var(--accent);
      }
      .toc nav a.subheading {
        padding-left: 22px;
      }
    }
  }
  @media (max-width: 1240px) {
    :global(.reading-area) {
      padding: 26px 28px 52px;
    }
    :global {
      .reading-area .toc {
        display: none;
      }
      .reading-area .toc-inline {
        display: block;
      }
    }
  }
  @media (max-width: 720px) {
    :global {
      .reading-area .landing-hero {
        grid-template-columns: minmax(0, 1fr);
        padding: 22px 20px;
      }
      .reading-area .landing-hero h1 {
        font-size: 28px;
      }
      .reading-area .landing :is(.article-body, .markdown) > ul:first-of-type {
        grid-template-columns: minmax(0, 1fr);
      }
    }
  }
  @media (max-width: 600px) {
    :global {
      .reading-area {
        padding: 20px 14px 40px;
      }
      .reading-area .article-heading h1 {
        font-size: 26px;
      }
      .reading-area .article-footer {
        grid-template-columns: 1fr;
      }
      .reading-area .article-footer .next {
        grid-column: 1;
      }
    }
  }
  @media print {
    :global {
      .reading-area {
        display: block;
        padding: 0;
      }
      .reading-area .toc,
      .reading-area .toc-inline,
      .reading-area .article-footer,
      .reading-area .article-body .heading-anchor,
      .reading-area .article-body .copy-code,
      .reading-area .copy-install,
      .reading-area .hero-actions,
      .reading-area .help-copy span {
        display: none;
      }
      .reading-area article {
        max-width: none;
      }
      .reading-area .landing-hero {
        background: none;
        box-shadow: none;
        padding: 0 0 18px;
        border: 0;
        border-bottom: 1px solid var(--border);
      }
      .reading-area .landing-hero::before {
        display: none;
      }
      .reading-area .landing :is(.article-body, .markdown) > ul:first-of-type {
        grid-template-columns: 1fr;
      }
      .reading-area .landing :is(.article-body, .markdown) > ul:first-of-type > li {
        box-shadow: none;
        break-inside: avoid;
      }
      .reading-area .article-body {
        color: var(--text);
      }
      .reading-area .article-body a[data-external]::after {
        content: " (" attr(href) ")";
      }
      .reading-area .article-body table {
        display: table;
        overflow: visible;
      }
      .reading-area .article-body tr,
      .reading-area .article-body blockquote,
      .reading-area .article-body .admonition {
        break-inside: avoid;
      }
      .reading-area .article-body pre {
        padding: 12px 14px;
        box-shadow: none;
      }
    }
  }
</style>
