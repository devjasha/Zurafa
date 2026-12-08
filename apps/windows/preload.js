const { contextBridge, ipcRenderer } = require('electron');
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
  branch: (dir) => ipcRenderer.invoke('branch', dir),
  models: (agent) => ipcRenderer.invoke('models', agent),
  type: (pane, text) => ipcRenderer.invoke('type', pane, text),
  onMessage: (f) => ipcRenderer.on('message', (_e, m) => f(m)),
  onLink: (f) => ipcRenderer.on('link', (_e, l) => f(l)),
  notify: (n) => ipcRenderer.send('notify', n),
  onReveal: (f) => ipcRenderer.on('reveal', (_e, pane) => f(pane)),
});
