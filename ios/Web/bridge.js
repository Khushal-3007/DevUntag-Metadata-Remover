const pendingCalls = new Map();
let nextId = 0;
function complete(id, result, error) {
  const call = pendingCalls.get(id);
  pendingCalls.delete(id);
  if (error) call.reject(new Error(error));
  else call.resolve(result);
}
window.pixelproof = {};
for (const name of ['pick','clean','inspect','destination','resetDestination','reveal']) {
  window.pixelproof[name] = (...args) => new Promise((resolve,reject) => {
    const id = ++nextId;
    pendingCalls.set(id, {resolve,reject});
    window.webkit.messageHandlers.devuntag.postMessage({ id, name, args });
  });
}
window.addEventListener('unhandledrejection', event => notice(event.reason.message));
