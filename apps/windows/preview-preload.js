// The preview page's only way out: a question for the pane, which main.js may type, offer or drop (preview.js).
const { contextBridge, ipcRenderer } = require('electron');
contextBridge.exposeInMainWorld('explain', (text) => ipcRenderer.send('preview-explain', String(text)));
