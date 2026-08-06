const safari = Application("Safari");
const systemEvents = Application("System Events");
const marketplaceOrigin = "https://www.adultdvdmarketplace.com";

function sleep(seconds) {
  delay(seconds);
}

function waitForPage(evaluate) {
  for (let attempt = 0; attempt < 40; attempt += 1) {
    sleep(0.5);
    if (evaluate("document.readyState") === "complete") return;
  }
}

function exactProductScript(title) {
  return `(() => {
    const wanted = ${JSON.stringify(title)};
    const normalize = value => value.toLowerCase().replace(/[^a-z0-9]/g, "");
    const link = [...document.querySelectorAll('a[href*="dvd_view_"]')]
      .find(item => normalize(item.textContent) === normalize(wanted));
    return link ? new URL(link.getAttribute('href'), document.baseURI).href : "";
  })()`;
}

function openPrivateSafariTab() {
  safari.activate();
  const windowCount = safari.windows.length;
  systemEvents.keystroke("n", { using: ["command down", "shift down"] });

  for (let attempt = 0; attempt < 10; attempt += 1) {
    sleep(0.5);
    if (safari.windows.length > windowCount) return safari.windows[0].currentTab();
  }

  throw new Error("Safari did not open a Private Browsing window. Grant DVD Organizer Accessibility permission, then try again.");
}

function run(argv) {
  const requestedTitle = argv[0];
  if (!requestedTitle) throw new Error("No DVD title was supplied.");

  const searchUrl = `${marketplaceOrigin}/xcart/adult_dvd/advanced_search.php?title=${encodeURIComponent(requestedTitle)}`;
  const searchScript = `window.location.href=${JSON.stringify(searchUrl)}; 'loading';`;
  const tab = openPrivateSafariTab();
  const evaluate = script => safari.doJavaScript(script, { in: tab });

  evaluate(searchScript);
  waitForPage(evaluate);
  const ageGate = evaluate("document.body.innerText.includes('requires you to read the following statements')");
  if (ageGate === true || ageGate === "true") {
    throw new Error("Adult DVD Marketplace needs a one-time confirmation in the Safari Private Browsing window. Complete it yourself, then run the app again.");
  }

  const productUrl = evaluate(exactProductScript(requestedTitle));
  if (!productUrl) throw new Error("No exact Adult DVD Marketplace product match was found.");
  tab.url = productUrl;
  waitForPage(evaluate);
  return evaluate("document.documentElement.outerHTML");
}
