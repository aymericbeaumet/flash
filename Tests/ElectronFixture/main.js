const { app, BrowserWindow, ipcMain } = require("electron");
const fs = require("fs");
const path = require("path");

function argValue(name, fallback) {
  const index = process.argv.indexOf(name);
  if (index >= 0 && process.argv[index + 1]) return process.argv[index + 1];
  return fallback;
}

const expectedFile = argValue("--expected-file", path.join(app.getPath("temp"), "flash-electron-expected.json"));
const stateFile = argValue("--state-file", path.join(app.getPath("temp"), "flash-electron-state.json"));

const state = {
  primary: 0,
  toggle: 0,
  workspaceBeta: 0,
  accountMenu: 0,
  channelEngineering: 0
};

function writeState() {
  fs.mkdirSync(path.dirname(stateFile), { recursive: true });
  fs.writeFileSync(stateFile, JSON.stringify(state, null, 2));
}

function html() {
  return `<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <title>Flash Electron Fixture</title>
  <style>
    * { box-sizing: border-box; }
    html, body {
      margin: 0;
      height: 100%;
      font: 14px -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
      background: #f8fafc;
      color: #172033;
      overflow: hidden;
    }
    .shell {
      display: flex;
      height: 100vh;
      width: 100vw;
      position: relative;
    }
    /* Full-window click-through portal layer like Slack/ChatGPT/Spotify toasts */
    .portal-overlay {
      position: fixed;
      inset: 0;
      pointer-events: none;
      z-index: 900;
    }
    .rail {
      width: 70px;
      background: #3f0e40;
      color: #fff;
      display: flex;
      flex-direction: column;
      justify-content: space-between;
      align-items: center;
      padding: 12px 8px;
      position: relative;
      flex-shrink: 0;
    }
    /* Full-rail click-through empty layer like Slack's left rail AXEmptyGroup */
    .rail-overlay {
      position: absolute;
      inset: 0;
      pointer-events: none;
    }
    .rail-stack {
      display: flex;
      flex-direction: column;
      gap: 10px;
      align-items: center;
    }
    .rail-btn {
      width: 40px;
      height: 40px;
      border-radius: 8px;
      background: rgba(255,255,255,0.18);
      color: #fff;
      border: 0;
      display: flex;
      align-items: center;
      justify-content: center;
      cursor: pointer;
    }
    .sidebar {
      width: 220px;
      background: #f3eff5;
      border-right: 1px solid #d7dee8;
      padding: 12px;
      display: flex;
      flex-direction: column;
      gap: 10px;
      flex-shrink: 0;
    }
    .tree-item, .option-item {
      padding: 6px 8px;
      border-radius: 5px;
      cursor: pointer;
    }
    main {
      flex: 1;
      padding: 16px 22px;
      display: flex;
      flex-direction: column;
      gap: 12px;
      min-width: 0;
      overflow: auto;
    }
    button, input, select, a {
      font: inherit;
      width: max-content;
    }
    .row {
      display: flex;
      flex-wrap: wrap;
      gap: 12px;
      align-items: center;
    }
    .chip {
      padding: 4px 10px;
      border: 1px solid #cbd5e1;
      border-radius: 6px;
      background: #fff;
      cursor: pointer;
    }
    .composer {
      border: 1px solid #94a3b8;
      border-radius: 6px;
      padding: 8px 10px;
      min-height: 36px;
      background: #fff;
    }
    a { color: #075985; }
  </style>
</head>
<body>
  <div class="portal-overlay"></div>
  <div class="shell">
    <!-- Slack-like workspace / account rail -->
    <nav class="rail" aria-label="Slack accounts">
      <div class="rail-overlay"></div>
      <div class="rail-stack" role="tablist" aria-label="Workspaces">
        <div class="rail-btn" role="tab" tabindex="0" aria-selected="true" aria-label="Workspace Alpha" data-flash-target="workspace-alpha" data-role="AXRadioButton">A</div>
        <div class="rail-btn" role="tab" tabindex="-1" aria-selected="false" aria-label="Workspace Beta" data-flash-target="workspace-beta" data-role="AXRadioButton" onclick="require('electron').ipcRenderer.send('fixture-state', 'workspaceBeta')">B</div>
        <div class="rail-btn" role="tab" tabindex="-1" aria-selected="false" aria-label="Workspace Gamma" data-flash-target="workspace-gamma" data-role="AXRadioButton">G</div>
      </div>
      <div class="rail-stack" role="toolbar" aria-label="Account controls">
        <button type="button" class="rail-btn" aria-haspopup="menu" aria-label="Account Menu" data-flash-target="account-menu" data-role="AXPopUpButton" onclick="require('electron').ipcRenderer.send('fixture-state', 'accountMenu')">Me</button>
      </div>
    </nav>

    <!-- Slack-like sidebar: delegated ARIA tree (no inline onclick on treeitems) + listbox -->
    <aside class="sidebar">
      <div id="channel-tree" role="tree" aria-label="Channels">
        <div class="tree-item" role="treeitem" tabindex="0" aria-expanded="true" data-flash-target="channel-general" data-role="AXRow"># general</div>
        <div class="tree-item" role="treeitem" tabindex="-1" data-channel="engineering" data-flash-target="channel-engineering" data-role="AXRow"># engineering</div>
      </div>
      <div role="listbox" aria-label="Quick account switcher">
        <div class="option-item" role="option" tabindex="0" aria-selected="true" data-flash-target="option-account-1" data-role="AXStaticText">Account One</div>
        <div class="option-item" role="option" tabindex="-1" aria-selected="false" data-flash-target="option-account-2" data-role="AXStaticText">Account Two</div>
      </div>
    </aside>

    <main>
      <div class="row">
        <button data-flash-target="primary" data-role="AXButton" onclick="require('electron').ipcRenderer.send('fixture-state', 'primary')">Electron Primary</button>
        <button disabled>Electron Disabled</button>
        <a href="#electron-link" data-flash-target="link" data-role="AXLink">Electron Link</a>
      </div>
      <div class="row">
        <label>
          Electron Input
          <input aria-label="Electron Input" data-flash-target="input" data-role="AXTextField" value="">
        </label>
        <select aria-label="Electron Select" data-flash-target="select" data-role="AXPopUpButton">
          <option selected>First</option>
          <option>Second</option>
        </select>
        <label>
          <input type="checkbox" aria-label="Electron Toggle" data-flash-target="toggle" data-role="AXCheckBox" onchange="require('electron').ipcRenderer.send('fixture-toggle', this.checked)">
          Electron Toggle
        </label>
      </div>
      <div class="row" role="menu" aria-label="Account actions">
        <div class="chip" role="menuitem" tabindex="-1" data-flash-target="menu-switch" data-role="AXMenuItem">Switch Account</div>
        <div class="chip" role="menuitem" data-flash-target="menu-prefs" data-role="AXMenuItem">Account Prefs</div>
      </div>
      <!-- Deeply nested virtualized feed wrapper (>5 AXGroup ancestors like Slack) -->
      <div class="v1"><div class="v2"><div class="v3"><div class="v4"><div class="v5"><div class="v6">
        <div class="row">
          <a href="#msg-link" data-flash-target="feed-link" data-role="AXLink">Message Link</a>
          <button type="button" class="chip" data-flash-target="feed-reaction" data-role="AXButton">Reaction +1</button>
          <div class="chip" aria-label="Reply Thread" data-flash-target="feed-onclick" data-role="AXGroup" onclick="void(0)">Reply Thread</div>
        </div>
      </div></div></div></div></div></div>
      <div class="composer" contenteditable="true" role="textbox" aria-label="Slack Composer" data-flash-target="composer" data-role="AXTextArea">Draft</div>
    </main>
  </div>
  <script>
    document.getElementById("channel-tree").addEventListener("click", (event) => {
      const row = event.target.closest("[data-channel]");
      if (row && row.getAttribute("data-channel") === "engineering") {
        require("electron").ipcRenderer.send("fixture-state", "channelEngineering");
      }
    });
  </script>
</body>
</html>`;
}

function collectExpectedTargets() {
  return Array.from(document.querySelectorAll("[data-flash-target]")).map((node) => {
    const rect = node.getBoundingClientRect();
    return {
      id: node.getAttribute("data-flash-target"),
      label: node.getAttribute("aria-label") || node.textContent.trim(),
      role: node.getAttribute("data-role"),
      domRect: {
        x: rect.x,
        y: rect.y,
        width: rect.width,
        height: rect.height
      }
    };
  });
}

app.commandLine.appendSwitch("force-renderer-accessibility");

ipcMain.on("fixture-state", (_event, key) => {
  state[key] = (state[key] || 0) + 1;
  writeState();
});

ipcMain.on("fixture-toggle", (_event, checked) => {
  state.toggle = checked ? 1 : 0;
  writeState();
});

app.whenReady().then(async () => {
  writeState();
  const win = new BrowserWindow({
    width: 1020,
    height: 680,
    show: false,
    title: "Flash Electron Fixture",
    webPreferences: {
      nodeIntegration: true,
      contextIsolation: false
    }
  });
  await win.loadURL(`data:text/html;charset=utf-8,${encodeURIComponent(html())}`);
  win.show();
  win.focus();
  const targets = await win.webContents.executeJavaScript(`(${collectExpectedTargets.toString()})()`);
  fs.mkdirSync(path.dirname(expectedFile), { recursive: true });
  fs.writeFileSync(expectedFile, JSON.stringify({ targets }, null, 2));
});

app.on("window-all-closed", () => {
  app.quit();
});
