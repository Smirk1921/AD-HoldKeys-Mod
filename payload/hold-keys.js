(() => {
  "use strict";

  const MOD_VERSION = "1.3.1";
  const INSTALL_FLAG = "__AD_HOLDKEYS_INSTALLED__";
  const STORAGE_KEY = "ad-holdkeys-ui-v2";
  const LEGACY_STORAGE_KEYS = ["ad-holdkeys-ui-v1"];
  const STOP_ALL_CODE = "F4";
  const VIEWPORT_MARGIN = 12;
  const MIN_EXPANDED_WIDTH = 260;
  const MIN_EXPANDED_HEIGHT = 300;
  const RESTORE_POLL_MS = 200;
  const RESTORE_TIMEOUT_MS = 60000;

  if (globalThis[INSTALL_FLAG]) return;
  globalThis[INSTALL_FLAG] = true;

  const keyDefinitions = Object.freeze([
    {
      id: "d",
      key: "d",
      code: "KeyD",
      keyCode: 68,
      hotkey: "F6",
      hotkeyCode: "F6",
      label: "维度提升"
    },
    {
      id: "m",
      key: "m",
      code: "KeyM",
      keyCode: 77,
      hotkey: "F7",
      hotkeyCode: "F7",
      label: "全部最大"
    },
    {
      id: "c",
      key: "c",
      code: "KeyC",
      keyCode: 67,
      hotkey: "F8",
      hotkeyCode: "F8",
      label: "大坍缩"
    },
    {
      id: "g",
      key: "g",
      code: "KeyG",
      keyCode: 71,
      hotkey: "F9",
      hotkeyCode: "F9",
      label: "反物质星系"
    },
    {
      id: "r",
      key: "r",
      code: "KeyR",
      keyCode: 82,
      hotkey: "F11",
      hotkeyCode: "F11",
      label: "复制器星系"
    },
    {
      id: "e",
      key: "e",
      code: "KeyE",
      keyCode: 69,
      hotkey: "F12",
      hotkeyCode: "F12",
      label: "永恒"
    }
  ]);

  const definitionsById = new Map(keyDefinitions.map(definition => [definition.id, definition]));
  const definitionsByHotkey = new Map(keyDefinitions.map(definition => [definition.hotkeyCode, definition]));
  // Intent survives a pause; only actually pressed keys need a keyup.
  const activeKeys = new Set();
  const pressedKeys = new Set();
  let restoreTask;
  let pendingRRelease = false;
  let lastHeartbeat = false;
  let pauseReason = "";
  let shuttingDown = false;

  let panel;
  let titleElement;
  let statusElement;
  let activityDot;
  let collapseButton;
  let restoreToggleInput;
  let dragState;
  let resizeFrame;
  let ipcRenderer;
  let retryTimer;
  let restoreCancelled = false;

  function readUiState() {
    try {
      const parsed = JSON.parse(localStorage.getItem(STORAGE_KEY) || "{}");
      return parsed && typeof parsed === "object" ? parsed : {};
    } catch {
      return {};
    }
  }

  function writeUiState(patch) {
    try {
      const next = { ...readUiState(), ...patch };
      localStorage.setItem(STORAGE_KEY, JSON.stringify(next));
    } catch {
      // UI persistence is optional and must never affect the game.
    }
  }

  function removeLegacyUiState() {
    for (const legacyKey of LEGACY_STORAGE_KEYS) {
      try {
        localStorage.removeItem(legacyKey);
      } catch {
        // Legacy cleanup is best-effort only.
      }
    }
  }

  try {
    ({ ipcRenderer } = require("electron"));
  } catch {
    ipcRenderer = undefined;
  }

  function syncMainHeartbeat() {
    // Keep ticking through pauses and a blocked final R keyup, even when minimized.
    const needed = !shuttingDown && (activeKeys.size > 0 || pendingRRelease);
    if (needed === lastHeartbeat || !ipcRenderer || typeof ipcRenderer.send !== "function") return;
    try {
      ipcRenderer.send("ad-holdkeys:heartbeat", needed);
      lastHeartbeat = needed;
    } catch {
      // Leave the transition unsent so the next reconciliation can retry it.
    }
  }

  function dispatchHeartbeatPulse() {
    if (shuttingDown || (!activeKeys.size && !pendingRRelease)) return;
    reconcileKeys(true);
  }

  function defineEventValue(event, name, value) {
    try {
      Object.defineProperty(event, name, {
        configurable: true,
        enumerable: true,
        get: () => value
      });
    } catch {
      // Mousetrap reads keyCode first and key as a fallback.
    }
  }

  function dispatchSyntheticKey(definition, type) {
    const event = new KeyboardEvent(type, {
      key: definition.key,
      code: definition.code,
      location: 0,
      repeat: false,
      bubbles: true,
      cancelable: true,
      composed: true
    });

    const charCode = type === "keypress" ? definition.key.charCodeAt(0) : 0;
    defineEventValue(event, "keyCode", charCode || definition.keyCode);
    defineEventValue(event, "which", charCode || definition.keyCode);
    defineEventValue(event, "charCode", charCode);
    document.dispatchEvent(event);
  }

  function updatePanel() {
    if (!panel) return;

    for (const button of panel.querySelectorAll("[data-key-id]")) {
      const isActive = activeKeys.has(button.dataset.keyId);
      button.classList.toggle("is-active", isActive);
      button.setAttribute("aria-pressed", String(isActive));
    }

    const activeLabels = keyDefinitions
      .filter(definition => activeKeys.has(definition.id))
      .map(definition => definition.key.toUpperCase());
    const isAnyActive = activeLabels.length > 0;

    const labels = activeLabels.join(" · ");
    let status = restoreTask ? "等待恢复" : "未启用";
    if (isAnyActive) status = `${pauseReason || "正在长按"}：${labels}`;
    if (pendingRRelease) status = isAnyActive ? `${status}（R 待释放）` : "R 待释放";
    panel.classList.toggle("is-any-active", isAnyActive);
    panel.classList.toggle("is-paused", Boolean(isAnyActive && pauseReason));
    if (activityDot) activityDot.hidden = !isAnyActive;
    if (statusElement) statusElement.textContent = status;
    if (titleElement) titleElement.title = status;
  }

  function persistActiveKeys() {
    if (!shuttingDown && isAutoRestoreEnabled()) writeUiState({ persistedActiveKeys: [...activeKeys] });
  }

  function isAutoRestoreEnabled() {
    return readUiState().autoRestore === true;
  }

  function cancelRestore() {
    // Also covers API calls before DOMContentLoaded and callbacks already queued.
    restoreCancelled = true;
    const task = restoreTask;
    restoreTask = undefined;
    if (task) window.clearTimeout?.(task.timer);
  }

  function setAutoRestore(enabled) {
    cancelRestore();
    writeUiState({ autoRestore: enabled, persistedActiveKeys: enabled ? [...activeKeys] : [] });
    if (restoreToggleInput) restoreToggleInput.checked = enabled;
    updatePanel();
  }

  function gameHotkeyLayerReady() {
    try {
      return Boolean(globalThis.ui && globalThis.ui.$viewModel &&
        globalThis.player && globalThis.player.options);
    } catch {
      return false;
    }
  }

  function restorePersistedKeys() {
    if (restoreCancelled || shuttingDown) return;
    const state = readUiState();
    if (state.autoRestore !== true || !Array.isArray(state.persistedActiveKeys)) return;
    const ids = new Set(state.persistedActiveKeys
      .filter(id => typeof id === "string")
      .map(id => id.toLowerCase())
      .filter(id => definitionsById.has(id)));
    if (!ids.size) return;

    const task = { deadline: Date.now() + RESTORE_TIMEOUT_MS };
    restoreTask = task;
    const attempt = () => {
      if (restoreTask !== task) return;
      if (!isAutoRestoreEnabled() || Date.now() >= task.deadline) {
        cancelRestore();
        updatePanel();
        return;
      }
      if (!gameHotkeyLayerReady()) {
        task.timer = window.setTimeout(attempt, RESTORE_POLL_MS);
        return;
      }
      restoreTask = undefined;
      for (const id of ids) activeKeys.add(id);
      reconcileKeys(false, true);
    };
    task.timer = window.setTimeout(attempt, RESTORE_POLL_MS);
    updatePanel();
  }

  function isEditing(element) {
    if (!element) return false;
    const tag = String(element.tagName || "").toLowerCase();
    if (element.isContentEditable || tag === "textarea" || tag === "select") return true;
    if (tag === "input" || (!tag && element.type)) {
      return !/^(button|checkbox|radio|range|reset|submit|color|file|image|hidden)$/i.test(element.type);
    }
    return Boolean(element.closest?.('[contenteditable="true"], [contenteditable=""], [role="textbox"], .CodeMirror'));
  }

  function progressBarOpen() {
    // GameKeyboard.bind("r", ..., "keyup") uses this exact guard in executeKey.
    return globalThis.ui?.$viewModel?.modal?.progressBar !== undefined;
  }

  function currentPauseReason() {
    if (isEditing(document.activeElement)) return "编辑中暂停";
    if (globalThis.player?.options?.hotkeys === false) return "游戏快捷键已关闭";
    if (progressBarOpen()) return "进度条暂停";
    return "";
  }

  function releaseKey(definition) {
    pressedKeys.delete(definition.id);
    // The game's keyup handler ignores R during progress. Retry even if F4
    // removed the last intent or the user is still editing when it finishes.
    if (definition.id === "r") pendingRRelease = progressBarOpen();
    dispatchSyntheticKey(definition, "keyup");
  }

  function updateRetryTimer() {
    // No second repeating key loop: this fallback only waits for a blocked
    // release or a paused renderer without a working main-process heartbeat.
    const needed = !shuttingDown && (pendingRRelease || (!lastHeartbeat && activeKeys.size && pauseReason));
    if (!needed) {
      if (retryTimer !== undefined) window.clearTimeout?.(retryTimer);
      retryTimer = undefined;
    } else if (retryTimer === undefined) {
      retryTimer = window.setTimeout(() => {
        retryTimer = undefined;
        if (!shuttingDown) reconcileKeys();
      }, RESTORE_POLL_MS);
    }
  }

  function reconcileKeys(pulse = false, intentChanged = false) {
    const previousPause = pauseReason;
    const wasPending = pendingRRelease;
    pauseReason = activeKeys.size ? currentPauseReason() : "";
    if (pendingRRelease && !progressBarOpen()) releaseKey(definitionsById.get("r"));
    for (const definition of keyDefinitions) {
      const { id } = definition;
      if (pressedKeys.has(id) && (pulse || pauseReason || !activeKeys.has(id))) releaseKey(definition);
      if (shuttingDown || pauseReason || !activeKeys.has(id) || pressedKeys.has(id)) continue;
      pressedKeys.add(id);
      dispatchSyntheticKey(definition, "keydown");
      // Only R uses Mousetrap's printable-character binding; all others use KeySpin.
      if (id === "r" && pressedKeys.has(id)) dispatchSyntheticKey(definition, "keypress");
    }
    if (shuttingDown) pendingRRelease = false;
    syncMainHeartbeat();
    updateRetryTimer();
    if (intentChanged || previousPause !== pauseReason || wasPending !== pendingRRelease) updatePanel();
  }

  function setKey(definition, enabled) {
    if (!definition || shuttingDown) return;
    const hadRestore = Boolean(restoreTask);
    cancelRestore();
    if (enabled === activeKeys.has(definition.id) && !hadRestore) return;
    if (enabled) activeKeys.add(definition.id);
    else activeKeys.delete(definition.id);
    persistActiveKeys();
    reconcileKeys(false, true);
  }

  function toggleKey(definition) {
    if (definition) setKey(definition, !activeKeys.has(definition.id));
  }

  function stopAll() {
    cancelRestore();
    activeKeys.clear();
    // F4 is also an explicit reset while restoration is waiting or timed out.
    persistActiveKeys();
    reconcileKeys(false, true);
  }

  function isCompactPanel() {
    return Boolean(panel) && (panel.classList.contains("is-minimized") ||
      panel.classList.contains("is-auto-compact"));
  }

  function hasRoomForExpandedPanel() {
    return window.innerWidth >= MIN_EXPANDED_WIDTH && window.innerHeight >= MIN_EXPANDED_HEIGHT;
  }

  function getPreferredPosition(state) {
    if (typeof state.preferredX === "number" && typeof state.preferredY === "number") {
      return { x: state.preferredX, y: state.preferredY };
    }
    if (typeof state.x === "number" && typeof state.y === "number") {
      return { x: state.x, y: state.y };
    }
    return undefined;
  }

  function clampPanelPosition(x, y) {
    const rect = panel.getBoundingClientRect();
    const maxX = Math.max(VIEWPORT_MARGIN, window.innerWidth - rect.width - VIEWPORT_MARGIN);
    const maxY = Math.max(VIEWPORT_MARGIN, window.innerHeight - rect.height - VIEWPORT_MARGIN);
    return {
      x: Math.max(VIEWPORT_MARGIN, Math.min(x, maxX)),
      y: Math.max(VIEWPORT_MARGIN, Math.min(y, maxY))
    };
  }

  function applyExpandedPosition(state) {
    const preferred = getPreferredPosition(state);
    if (preferred) {
      const position = clampPanelPosition(preferred.x, preferred.y);
      panel.style.left = `${position.x}px`;
      panel.style.top = `${position.y}px`;
      panel.style.right = "auto";
      panel.style.bottom = "auto";
      return;
    }

    panel.style.left = "";
    panel.style.top = "";
    panel.style.right = "";
    panel.style.bottom = "";
  }

  function saveExpandedPosition() {
    if (!panel || isCompactPanel()) return;
    const rect = panel.getBoundingClientRect();
    writeUiState({
      preferredX: Math.round(rect.left),
      preferredY: Math.round(rect.top)
    });
  }

  function updateCompactUi(compact, manuallyMinimized) {
    if (titleElement) titleElement.textContent = compact ? "长按" : "自动长按";
    if (collapseButton) {
      collapseButton.hidden = compact && !manuallyMinimized;
      collapseButton.textContent = manuallyMinimized ? "▸" : "—";
      collapseButton.setAttribute("aria-label", manuallyMinimized ? "展开面板" : "最小化面板");
    }
    if (panel) panel.setAttribute("aria-expanded", String(!compact));
  }

  function relayoutPanel() {
    if (!panel) return;
    endDrag();
    const state = readUiState();
    const manuallyMinimized = state.minimized === true;
    const autoCompact = !manuallyMinimized && !hasRoomForExpandedPanel();

    panel.classList.toggle("is-minimized", manuallyMinimized);
    panel.classList.toggle("is-auto-compact", autoCompact);

    const compact = manuallyMinimized || autoCompact;
    if (!compact) applyExpandedPosition(state);
    updateCompactUi(compact, manuallyMinimized);
  }

  function setPanelMinimized(minimized, persist = true) {
    if (!panel) return;

    endDrag();
    if (persist) writeUiState({ minimized });
    relayoutPanel();
  }

  function restorePanelState() {
    relayoutPanel();
  }

  function scheduleRelayout() {
    if (resizeFrame !== undefined) return;
    resizeFrame = window.requestAnimationFrame(() => {
      resizeFrame = undefined;
      relayoutPanel();
    });
  }

  function beginDrag(event) {
    if (dragState || isCompactPanel() || event.isPrimary === false ||
        event.button !== 0 || event.target.closest("button")) return;

    const rect = panel.getBoundingClientRect();
    dragState = {
      handle: event.currentTarget,
      pointerId: event.pointerId,
      moved: false,
      offsetX: event.clientX - rect.left,
      offsetY: event.clientY - rect.top
    };

    panel.classList.add("is-dragging");
    try {
      dragState.handle.setPointerCapture?.(event.pointerId);
    } catch {
      // Window listeners also cover hosts without pointer capture.
    }
    event.preventDefault();
  }

  function moveDrag(event) {
    if (!dragState || event.pointerId !== dragState.pointerId) return;

    const position = clampPanelPosition(
      event.clientX - dragState.offsetX,
      event.clientY - dragState.offsetY
    );
    dragState.moved = true;
    panel.style.left = `${position.x}px`;
    panel.style.top = `${position.y}px`;
    panel.style.right = "auto";
    panel.style.bottom = "auto";
  }

  function endDrag(event) {
    if (!dragState) return;
    if (event && event.pointerId !== dragState.pointerId) return;

    const { handle, pointerId, moved } = dragState;
    dragState = undefined;
    panel.classList.remove("is-dragging");
    try {
      if (handle.hasPointerCapture?.(pointerId)) handle.releasePointerCapture(pointerId);
    } catch {
      // The pointer may have gone away before blur or lostpointercapture.
    }
    if (moved) saveExpandedPosition();
  }

  function createButton(definition) {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "ad-holdkeys__key";
    button.dataset.keyId = definition.id;
    button.setAttribute("aria-pressed", "false");
    button.setAttribute("aria-label", `${definition.key.toUpperCase()}：${definition.label}，快捷键 ${definition.hotkey}`);
    button.innerHTML = `
      <kbd>${definition.hotkey}</kbd>
      <span class="ad-holdkeys__key-main">${definition.key.toUpperCase()}</span>
      <span class="ad-holdkeys__key-name">${definition.label}</span>
    `;
    return button;
  }

  function createRestoreToggle() {
    const row = document.createElement("label");
    row.className = "ad-holdkeys__restore";
    row.title = "开启后，关闭游戏时正在长按的按键会在下次启动游戏时自动恢复";

    restoreToggleInput = document.createElement("input");
    restoreToggleInput.type = "checkbox";
    restoreToggleInput.checked = isAutoRestoreEnabled();

    const text = document.createElement("span");
    text.textContent = "重启游戏后恢复长按";

    row.append(restoreToggleInput, text);
    restoreToggleInput.addEventListener("change", () => {
      setAutoRestore(restoreToggleInput.checked);
    });
    return row;
  }

  function createPanel() {
    panel = document.createElement("section");
    panel.id = "ad-holdkeys-panel";
    panel.className = "ad-holdkeys";
    panel.setAttribute("role", "region");
    panel.setAttribute("aria-label", "自动长按控制面板");

    const header = document.createElement("div");
    header.className = "ad-holdkeys__header";
    header.dataset.dragHandle = "true";

    titleElement = document.createElement("span");
    titleElement.className = "ad-holdkeys__title";
    titleElement.textContent = "自动长按";

    activityDot = document.createElement("span");
    activityDot.className = "ad-holdkeys__activity-dot";
    activityDot.hidden = true;
    activityDot.setAttribute("aria-hidden", "true");

    collapseButton = document.createElement("button");
    collapseButton.type = "button";
    collapseButton.className = "ad-holdkeys__collapse";
    collapseButton.setAttribute("aria-label", "最小化面板");
    collapseButton.textContent = "—";

    const headerActions = document.createElement("span");
    headerActions.className = "ad-holdkeys__header-actions";
    headerActions.append(activityDot, collapseButton);
    header.append(titleElement, headerActions);

    const body = document.createElement("div");
    body.className = "ad-holdkeys__body";

    const buttonGrid = document.createElement("div");
    buttonGrid.className = "ad-holdkeys__grid";
    for (const definition of keyDefinitions) buttonGrid.append(createButton(definition));

    const restoreToggle = createRestoreToggle();

    const footer = document.createElement("div");
    footer.className = "ad-holdkeys__footer";

    statusElement = document.createElement("span");
    statusElement.className = "ad-holdkeys__status";
    statusElement.textContent = "未启用";

    const stopButton = document.createElement("button");
    stopButton.type = "button";
    stopButton.className = "ad-holdkeys__stop";
    stopButton.dataset.action = "stop-all";
    stopButton.innerHTML = `停止全部 <kbd>${STOP_ALL_CODE}</kbd>`;

    footer.append(statusElement, stopButton);
    body.append(buttonGrid, restoreToggle, footer);
    panel.append(header, body);
    document.body.append(panel);

    header.addEventListener("pointerdown", beginDrag);
    header.addEventListener("lostpointercapture", endDrag);
    window.addEventListener("pointermove", moveDrag, true);
    window.addEventListener("pointerup", endDrag, true);
    window.addEventListener("pointercancel", endDrag, true);
    window.addEventListener("blur", () => endDrag());

    collapseButton.addEventListener("click", () => {
      if (panel.classList.contains("is-auto-compact")) return;
      setPanelMinimized(!panel.classList.contains("is-minimized"));
    });

    header.addEventListener("click", event => {
      if (panel.classList.contains("is-minimized") && !event.target.closest("button")) {
        setPanelMinimized(false);
      }
    });

    panel.addEventListener("click", event => {
      const stop = event.target.closest("[data-action='stop-all']");
      if (stop) {
        stopAll();
        return;
      }

      const keyButton = event.target.closest("[data-key-id]");
      if (keyButton) toggleKey(definitionsById.get(keyButton.dataset.keyId));
    });

    restorePanelState();
    updatePanel();
  }

  function handleGlobalKeydown(event) {
    const stop = event.code === STOP_ALL_CODE;
    const definition = definitionsByHotkey.get(event.code);
    const modified = event.altKey || event.ctrlKey || event.shiftKey || event.metaKey;
    if (modified || (!stop && (!definition || isEditing(document.activeElement) || event.isComposing))) {
      if (restoreTask && event.isTrusted) {
        cancelRestore();
        updatePanel();
      }
      return;
    }

    // The game's own F12 achievement listens on document. Pass the first press through.
    if (event.code !== "F12" || event.repeat) {
      event.preventDefault();
      event.stopImmediatePropagation();
    }
    if (event.repeat) return;
    if (stop) stopAll();
    else toggleKey(definition);
  }

  function install() {
    if (document.getElementById("ad-holdkeys-panel")) return;
    removeLegacyUiState();
    createPanel();
    window.addEventListener("keydown", handleGlobalKeydown, true);
    window.addEventListener("resize", scheduleRelayout);
    window.addEventListener("beforeunload", () => {
      // Release delivered keys without clearing the user's persisted intent.
      shuttingDown = true;
      cancelRestore();
      for (const definition of keyDefinitions) {
        if (pressedKeys.has(definition.id)) releaseKey(definition);
      }
      pressedKeys.clear();
      pendingRRelease = false;
      syncMainHeartbeat();
    });
    restorePersistedKeys();
  }

  globalThis.ADHoldKeys = Object.freeze({
    version: MOD_VERSION,
    start: key => setKey(definitionsById.get(String(key).toLowerCase()), true),
    stop: key => setKey(definitionsById.get(String(key).toLowerCase()), false),
    toggle: key => toggleKey(definitionsById.get(String(key).toLowerCase())),
    stopAll,
    setAutoRestore: value => setAutoRestore(Boolean(value)),
    autoRestoreEnabled: () => isAutoRestoreEnabled(),
    setMinimized: value => setPanelMinimized(Boolean(value)),
    relayout: relayoutPanel,
    activeKeys: () => [...activeKeys],
    __mainTick: dispatchHeartbeatPulse
  });

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", install, { once: true });
  } else {
    install();
  }
})();
