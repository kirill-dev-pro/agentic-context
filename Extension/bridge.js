// Carries what the call scripts see (in the page's world, where they cannot reach the extension) to
// the extension's background, which passes it on to the Agentic Context app.
document.addEventListener('agentic-context:page', (event) => {
  let message;
  try {
    message = JSON.parse(event.detail);
  } catch {
    return;
  }
  try {
    chrome.runtime.sendMessage(message).catch(() => {});
  } catch {
    // the extension was reloaded: this page keeps the old copy until it is reloaded too
  }
});
