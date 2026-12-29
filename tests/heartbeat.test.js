"use strict";

const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const { EventEmitter } = require("node:events");

function fixture() {
  const main = { exports: {} };
  const app = new EventEmitter();
  const ipcMain = new EventEmitter();
  const intervals = new Set();
  const timers = new Set();
  const calls = [];
  const blockers = new Set();
  const powerSaveBlocker = {
    start() { const id = Symbol(); blockers.add(id); return id; },
    stop: id => blockers.delete(id),
    isStarted: id => blockers.has(id)
  };
  const file = path.join(__dirname, "../payload/hold-keys-main.js");
  vm.runInNewContext(fs.readFileSync(file, "utf8"), {
    module: main, require: () => ({ app, ipcMain, powerSaveBlocker }),
    setTimeout(fn) { timers.add(fn); return fn; }, clearTimeout: fn => timers.delete(fn),
    setInterval(fn) { intervals.add(fn); return fn; }, clearInterval: fn => intervals.delete(fn)
  });
  main.exports.install();
  main.exports.install();
  assert.equal(ipcMain.listenerCount("ad-holdkeys:heartbeat"), 1);
  function attach() {
    const window = new EventEmitter();
    const wc = new EventEmitter();
    window.webContents = wc;
    window.isDestroyed = wc.isDestroyed = () => false;
    wc.executeJavaScript = () => new Promise(resolve => calls.push(resolve));
    window.send = enabled => ipcMain.emit("ad-holdkeys:heartbeat", { sender: wc }, enabled);
    main.exports.attachWindow(window);
    return window;
  }
  function check(running, pending = false) {
    assert.equal(intervals.size, Number(running));
    assert.equal(blockers.size, Number(running));
    assert.equal(timers.size, Number(pending));
  }
  return { attach, app, calls, check, tick: () => [...intervals][0](), expire: () => [...timers][0]() };
}

test("late promises cannot unlock newer ticks after timeout or restart", async () => {
  const f = fixture();
  const win = f.attach();
  win.send(true);
  win.send(true);
  f.tick(); f.tick();
  assert.equal(f.calls.length, 1);
  f.expire(); f.tick();
  f.calls[0](); await new Promise(setImmediate);
  f.check(true, true);
  f.tick();
  assert.equal(f.calls.length, 2);
  win.send(false); win.send(true); f.tick();
  f.calls[1](); await new Promise(setImmediate);
  f.tick();
  assert.equal(f.calls.length, 3);
  f.calls[2](); await new Promise(setImmediate);
  f.check(true);
  win.send(false); f.check(false);
});

test("only the current window controls pulse and power lifetimes", () => {
  const f = fixture();
  const old = f.attach();
  old.send(true); f.tick();
  const win = f.attach();
  f.check(false);
  old.send(true); f.check(false);
  win.send(true); f.tick();
  old.send(false); old.emit("closed"); old.webContents.emit("destroyed");
  win.webContents.emit("did-start-navigation", {}, "", false, false);
  f.check(true, true);
  win.webContents.emit("render-process-gone"); f.check(false);
  win.send(true); win.webContents.emit("did-start-navigation", {}, "", false, true); f.check(false);
  win.send(true); win.webContents.emit("destroyed"); f.check(false);
  const next = f.attach();
  next.send(true); next.emit("closed"); f.check(false);
  f.attach().send(true); f.app.emit("before-quit"); f.check(false);
});

test("a synchronous renderer failure does not lock the next pulse", () => {
  const f = fixture();
  const win = f.attach();
  win.send(true);
  const execute = win.webContents.executeJavaScript;
  win.webContents.executeJavaScript = () => { throw Error("navigation"); };
  f.tick(); f.check(true);
  win.webContents.executeJavaScript = execute;
  f.tick(); f.check(true, true);
});
