<script lang="ts">
  let { name, size = 18 }: { name: string; size?: number } = $props();
  const paths: Record<string, string> = {
    home: "m3 10 9-7 9 7v10H3z M9 20v-7h6v7",
    docs: "M4 3h6l2 2 2-2h6v17h-6l-2 1-2-1H4z M12 5v16 M6 8h3 M15 8h3 M6 12h3 M15 12h3",
    mappings: "M3 5h18v14H3z M6 9h1 M10 9h1 M14 9h1 M18 9h.1 M6 13h1 M10 13h1 M14 13h4 M8 16h8",
    keyboard: "M2 7h20v11H2z M5 10h2 M9 10h2 M13 10h2 M17 10h2 M5 14h2 M9 14h6 M17 14h2 M12 3v4",
    commands: "m5 5 6 6-6 6 M13 18h6",
    plugins: "M9 3v4 M15 3v4 M6 7h12v4a6 6 0 0 1-6 6v4 M6 11a6 6 0 0 0 6 6",
    state: "M3 12h4l3-8 4 16 3-8h4",
    logs: "M5 4h14v16H5z M8 8h8 M8 12h8 M8 16h5",
    clipboard: "M9 5H5v16h14V5h-4 M9 3h6v4H9z M8 12h8 M8 16h5",
    copy: "M8 4h11a2 2 0 0 1 2 2v13a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2z M4 17H3a2 2 0 0 1-2-2V3a2 2 0 0 1 2-2h11a2 2 0 0 1 2 2v1",
    search: "M10 17a7 7 0 1 0 0-14 7 7 0 0 0 0 14 M15 15l6 6",
    arrow: "M4 12h15 M13 6l6 6-6 6",
    bolt: "m13 2-9 12h7l-1 8 10-13h-7z",
    grid: "M3 3h7v7H3z M14 3h7v7h-7z M3 14h7v7H3z M14 14h7v7h-7z",
    close: "m6 6 12 12 M6 18 18 6",
    check: "m5 12 4 4L19 6",
    settings: "M4 6h16 M4 12h16 M4 18h16 M8 3v6 M16 9v6 M9 15v6",
    chevron: "m9 5 7 7-7 7",
    shield: "m12 3 8 3v6c0 5-8 9-8 9s-8-4-8-9V6z M8 12l3 3 5-6",
    menu: "M4 6h16 M4 12h16 M4 18h16",
    warning: "M12 3 2 21h20L12 3z M12 9v5 M12 17h.01",
    monitors: "M3 17a9 9 0 0 1 18 0 M12 17l4.5-5 M5.6 10.6l1.1 1.1 M12 8v1.5 M18.4 10.6l-1.1 1.1",
    telemetry:
      "M12 12v9 M9 21h6 M8.5 8.5a5 5 0 0 0 0 7 M15.5 8.5a5 5 0 0 1 0 7 M5.6 5.6a9 9 0 0 0 0 12.8 M18.4 5.6a9 9 0 0 1 0 12.8 M12 12h.01",
    refresh: "M20 11a8 8 0 1 0-2.3 5.7 M20 4v7h-7",
    trash: "M4 7h16 M10 11v6 M14 11v6 M6 7l1 13h10l1-13 M9 7V4h6v3",
    image: "M3 5h18v14H3z M3 16l5-5 4 4 3-3 6 6 M15.5 9.5h.01",
    text: "M4 6h16 M4 10h16 M4 14h10 M4 18h12",
    files: "M6 3h8l4 4v14H6z M14 3v4h4",
    html: "m8 7-5 5 5 5 M16 7l5 5-5 5",
    pin: "M9 3h6 M10 3v6l-3 4h10l-3-4V3 M12 13v8",
    github:
      "M8 0C3.6 0 0 3.6 0 8c0 3.5 2.3 6.5 5.5 7.6.4.1.5-.2.5-.4 0-.2 0-.8 0-1.5-2 .4-2.5-.5-2.7-.9-.1-.3-.5-1-.8-1.2-.3-.1-.7-.5 0-.5.6 0 1.1.6 1.2.8.7 1.2 1.9.9 2.4.7 0-.5.2-.9.5-1.1-1.8-.2-3.7-.9-3.7-3.9 0-.9.3-1.6.8-2.2 0-.2-.3-1 .1-2.1 0 0 .7-.2 2.2.8.7-.2 1.3-.2 2-.2s1.4 0 2 .2c1.5-1 2.2-.8 2.2-.8.5 1.1.2 1.9.1 2.1.5.6.8 1.3.8 2.2 0 3.1-1.9 3.7-3.6 3.9.3.3.5.8.5 1.5 0 1.1 0 1.9 0 2.2 0 .2.1.5.5.4A8 8 0 0 0 16 8c0-4.4-3.6-8-8-8",
  };
  const filled = $derived(name === "github");
</script>

<svg
  width={size}
  height={size}
  viewBox={filled ? "0 0 16 16" : "0 0 24 24"}
  fill={filled ? "currentColor" : "none"}
  stroke={filled ? "none" : "currentColor"}
  stroke-width={filled ? undefined : "1.6"}
  stroke-linecap={filled ? undefined : "round"}
  stroke-linejoin={filled ? undefined : "round"}
  aria-hidden="true"><path d={paths[name] ?? paths.docs} /></svg
>
