const { contextBridge, ipcRenderer, webUtils } = require('electron');
/** The paths of Files the user dropped or pasted. Never a string the page names, and a File made in JS has no path:
 *  so the page can't have the main process read a file the user didn't hand it. */
const filePaths = (files) => Array.from(files || []).flatMap((f) => {
  if (!(f instanceof File)) return [];
  try { const p = webUtils.getPathForFile(f); return typeof p === 'string' && p ? [p] : []; } catch { return []; }
});
contextBridge.exposeInMainWorld('zurafa', {
  send: (msg) => ipcRenderer.send('send', msg),
  ready: () => ipcRenderer.send('ready'),
  copy: (text) => ipcRenderer.send('copy', text),
  paste: () => ipcRenderer.invoke('paste'),
  folder: () => ipcRenderer.invoke('folder'),
  open: (url) => ipcRenderer.send('open', url),
  captainFolder: (name) => ipcRenderer.send('captain-folder', name),
  look: () => ipcRenderer.invoke('look'),
  chrome: (c) => ipcRenderer.send('chrome', c),
  appIcon: (id) => ipcRenderer.send('app-icon', id),
  branch: (dir) => ipcRenderer.invoke('branch', dir),
  models: (agent) => ipcRenderer.invoke('models', agent),
  image: (url) => ipcRenderer.invoke('image', url),
  type: (pane, text, enter) => ipcRenderer.invoke('type', pane, text, enter),
  attach: {
    pick: (pane) => ipcRenderer.invoke('attach-pick', pane),
    paths: (pane, files) => ipcRenderer.invoke('attach-paths', pane, filePaths(files)),
    clipboard: (pane) => ipcRenderer.invoke('attach-clipboard', pane),
  },
  previewOpen: (file, pane) => ipcRenderer.invoke('preview-open', file, pane),
  previewPlace: (rect, agent) => ipcRenderer.send('preview-place', rect, agent),
  previewClose: () => ipcRenderer.send('preview-close'),
  onPreviewAsk: (f) => ipcRenderer.on('preview-ask', (_e, text) => f(text)),
  onMessage: (f) => ipcRenderer.on('message', (_e, m) => f(m)),
  onLink: (f) => ipcRenderer.on('link', (_e, l) => f(l)),
  notify: (n) => ipcRenderer.send('notify', n),
  onReveal: (f) => ipcRenderer.on('reveal', (_e, pane) => f(pane)),
});
