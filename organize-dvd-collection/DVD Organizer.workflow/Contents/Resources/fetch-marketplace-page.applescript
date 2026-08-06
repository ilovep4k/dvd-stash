ObjC.import("AppKit");

const currentApplication = Application.currentApplication();
currentApplication.includeStandardAdditions = true;
const marketplaceOrigin = "https://www.adultdvdmarketplace.com";

function sleep(seconds) {
  delay(seconds);
}

function defaultBrowserPath() {
  const url = $.NSURL.URLWithString(marketplaceOrigin);
  const applicationUrl = $.NSWorkspace.sharedWorkspace.URLForApplicationToOpenURL(url);
  return applicationUrl ? ObjC.unwrap(applicationUrl.path) : "";
}

function shellQuote(value) {
  return `'${value.replace(/'/g, "'\\''")}'`;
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

function ensureConfirmed(evaluate) {
  const ageGate = evaluate("document.body.innerText.includes('requires you to read the following statements')");
  if (ageGate === true || ageGate === "true") {
    throw new Error("Adult DVD Marketplace needs a one-time confirmation in your default browser. Complete it yourself, then run the Quick Action again.");
  }
}

function fetchInSafari(searchScript, matchScript) {
  const safari = Application("Safari");
  safari.activate();
  if (safari.documents.length === 0) safari.Document().make();
  const document = safari.documents[0];
  const evaluate = script => safari.doJavaScript(script, { in: document });
  evaluate(searchScript);
  waitForPage(evaluate);
  ensureConfirmed(evaluate);
  const productUrl = evaluate(matchScript);
  if (!productUrl) throw new Error("No exact Adult DVD Marketplace product match was found.");
  document.url = productUrl;
  waitForPage(evaluate);
  return evaluate("document.documentElement.outerHTML");
}

function fetchInChrome(searchScript, matchScript) {
  const chrome = Application("Google Chrome");
  chrome.activate();
  if (chrome.windows.length === 0) chrome.Window().make();
  const tab = chrome.windows[0].activeTab();
  const evaluate = script => tab.execute({ javascript: script });
  evaluate(searchScript);
  waitForPage(evaluate);
  ensureConfirmed(evaluate);
  const productUrl = evaluate(matchScript);
  if (!productUrl) throw new Error("No exact Adult DVD Marketplace product match was found.");
  tab.url = productUrl;
  waitForPage(evaluate);
  return evaluate("document.documentElement.outerHTML");
}

function run(argv) {
  const requestedTitle = argv[0];
  if (!requestedTitle) throw new Error("No DVD title was supplied.");

  const searchUrl = `${marketplaceOrigin}/xcart/adult_dvd/advanced_search.php?title=${encodeURIComponent(requestedTitle)}`;
  const searchScript = `window.location.href=${JSON.stringify(searchUrl)}; 'loading';`;
  const matchScript = exactProductScript(requestedTitle);
  const browserPath = defaultBrowserPath();
  currentApplication.doShellScript(`/usr/bin/open ${shellQuote(searchUrl)}`);
  sleep(1);

  if (browserPath.endsWith("/Safari.app")) return fetchInSafari(searchScript, matchScript);
  if (browserPath.endsWith("/Google Chrome.app")) return fetchInChrome(searchScript, matchScript);
  throw new Error("The default browser opened Adult DVD Marketplace, but live capture currently supports Safari or Google Chrome. Firefox can be used to save a page in Metadata Sources instead.");
}
