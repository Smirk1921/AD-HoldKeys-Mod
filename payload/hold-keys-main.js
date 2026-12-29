"use strict";

const { app, ipcMain, powerSaveBlocker } = require("electron");

const HEARTBEAT_MS = 40;
const TICK_TIMEOUT_MS = 250;
const HEARTBEAT_CHANNEL = "ad-holdkeys:heartbeat";
const TICK_EXPRESSION = "globalThis.ADHoldKeys && globalThis.ADHoldKeys.__mainTick();";

let installed = false;
let targetWindow;
let heartbeatTimer;
let powerBlockerId;
let pendingTick;

function hasUsableWindow() {
  return targetWindow && !targetWindow.isDestroyed() && targetWindow.webContents && !targetWindow.webContents.isDestroyed();
}

function stopPowerBlocker() {
  if (powerBlockerId === undefined) return;
  try {
    if (powerSaveBlocker.isStarted(powerBlockerId)) powerSaveBlocker.stop(powerBlockerId);
  } catch {
    // The blocker may already have been released during shutdown.
  }
  powerBlockerId = undefined;
}

function executeTick() {
  if (pendingTick || heartbeatTimer === undefined) return;
  if (!hasUsableWindow()) {
    stopHeartbeat();
    return;
  }

  // Each closure owns just one tick. A late result must not clear a newer watchdog.
  const finish = () => {
    if (pendingTick !== finish) return;
    clearTimeout(watchdog);
    pendingTick = undefined;
  };
  const watchdog = setTimeout(finish, TICK_TIMEOUT_MS);
  pendingTick = finish;
  try {
    targetWindow.webContents.executeJavaScript(TICK_EXPRESSION).then(finish, finish);
  } catch {
    finish();
    if (!hasUsableWindow()) stopHeartbeat();
  }
}

function startHeartbeat() {
  if (!hasUsableWindow() || heartbeatTimer !== undefined) return;
  heartbeatTimer = setInterval(executeTick, HEARTBEAT_MS);
  try {
    powerBlockerId = powerSaveBlocker.start("prevent-app-suspension");
  } catch {
    // A missing power service must not prevent foreground pulses.
  }
}

function stopHeartbeat() {
  if (heartbeatTimer !== undefined) clearInterval(heartbeatTimer);
  heartbeatTimer = undefined;
  if (pendingTick) pendingTick();
  stopPowerBlocker();
}

function attachWindow(window) {
  if (targetWindow === window) return;
  stopHeartbeat();
  targetWindow = window;
  const stop = () => {
    if (targetWindow === window) stopHeartbeat();
  };
  const detach = () => {
    stop();
    if (targetWindow === window) targetWindow = undefined;
  };
  window.once("closed", detach);
  window.webContents.once("destroyed", detach);
  window.webContents.on("render-process-gone", stop);
  window.webContents.on("did-start-navigation", (_event, _url, inPlace, mainFrame) => {
    if (mainFrame && !inPlace) stop();
  });
}

function install() {
  if (installed) return;
  installed = true;
  ipcMain.on(HEARTBEAT_CHANNEL, (event, enabled) => {
    if (!hasUsableWindow() || event.sender !== targetWindow.webContents) return;
    if (enabled === true) startHeartbeat();
    else if (enabled === false) stopHeartbeat();
  });
  app.on("before-quit", stopHeartbeat);
}

module.exports = { install, attachWindow };
