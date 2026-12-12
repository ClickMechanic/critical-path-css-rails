const penthouse = require('penthouse');
const puppeteer = require(require.resolve('puppeteer', { paths: [require.resolve('penthouse')] }));
const fs = require('fs');

const penthouseOptions = JSON.parse(process.argv[2]);
const allowedBaseUrl = process.argv[3] || penthouseOptions.url;

const STDOUT_FD = 1;
const STDERR_FD = 2;

const LOCAL_SCHEMES = ['data:', 'blob:', 'about:'];
const DEFAULT_PORTS = { 'http:': '80', 'https:': '443' };

function parseHttpUrl(value) {
  let url;
  try {
    url = new URL(value);
  } catch (e) {
    return null;
  }
  return DEFAULT_PORTS[url.protocol] ? url : null;
}

function effectivePort(url) {
  return url.port || DEFAULT_PORTS[url.protocol];
}

function isDefaultPort(url) {
  return Object.values(DEFAULT_PORTS).includes(effectivePort(url));
}

function buildRequestFilter(baseUrl) {
  const base = parseHttpUrl(baseUrl);
  if (!base) {
    throw new Error('base_url must be an absolute http(s) URL: ' + baseUrl);
  }

  return function isAllowed(requestUrl) {
    if (LOCAL_SCHEMES.some(scheme => requestUrl.startsWith(scheme))) {
      return true;
    }
    const url = parseHttpUrl(requestUrl);
    if (!url || url.username || url.password) {
      return false;
    }
    if (url.hostname !== base.hostname) {
      return false;
    }
    if (effectivePort(url) === effectivePort(base)) {
      return true;
    }
    // Allow an http <-> https switch on the standard ports of the same host.
    return isDefaultPort(url) && isDefaultPort(base);
  };
}

// Penthouse registers its own 'request' handler and calls continue() on it.
// Only one handler may resolve an intercepted request, so ours runs first and
// Penthouse's handlers only ever see requests that stay on the allowed host.
async function restrictPage(page, isAllowed) {
  if (page.__requestsRestricted) {
    return;
  }
  page.__requestsRestricted = true;

  const delegates = [];
  const originalOn = page.on.bind(page);
  const originalSetInterception = page.setRequestInterception.bind(page);

  originalOn('request', request => {
    if (!isAllowed(request.url())) {
      // A 204 answer cancels a navigation (meta refresh, redirect, frame)
      // without replacing the current document with an error page.
      const blocked = request.isNavigationRequest()
        ? request.respond({ status: 204, body: '' })
        : request.abort('blockedbyclient');
      blocked.catch(() => {});
      return;
    }
    if (delegates.length === 0) {
      request.continue().catch(() => {});
      return;
    }
    delegates.forEach(handler => handler(request));
  });

  page.on = page.addListener = function(event, handler) {
    if (event === 'request') {
      delegates.push(handler);
      return page;
    }
    return originalOn(event, handler);
  };
  page.setRequestInterception = () => originalSetInterception(true);

  await originalSetInterception(true);
}

async function launchRestrictedBrowser(isAllowed) {
  const browser = await puppeteer.launch({
    args: [
      '--disable-setuid-sandbox',
      '--no-sandbox',
      '--ignore-certificate-errors',
      // Speculative connections (preconnect, DNS prefetch, prerender) bypass
      // per-page request interception.
      '--dns-prefetch-disable',
      '--disable-features=NetworkPrediction,NoStatePrefetch'
    ],
    ignoreHTTPSErrors: true,
    defaultViewport: {
      width: penthouseOptions.width || 1300,
      height: penthouseOptions.height || 900
    }
  });

  const pages = await browser.pages();
  await Promise.all(pages.map(page => restrictPage(page, isAllowed)));

  const originalNewPage = browser.newPage.bind(browser);
  browser.newPage = async function() {
    const page = await originalNewPage();
    await restrictPage(page, isAllowed);
    return page;
  };

  return browser;
}

async function main() {
  const isAllowed = buildRequestFilter(allowedBaseUrl);
  if (!isAllowed(penthouseOptions.url)) {
    throw new Error('url ' + penthouseOptions.url + ' is not on the host of base_url ' + allowedBaseUrl);
  }

  const browser = await launchRestrictedBrowser(isAllowed);
  try {
    return await penthouse(Object.assign({}, penthouseOptions, {
      puppeteer: { getBrowser: () => browser }
    }));
  } finally {
    await browser.close();
  }
}

main().then(function(criticalCss) {
  fs.writeSync(STDOUT_FD, criticalCss);
}).catch(function(err) {
  fs.writeSync(STDERR_FD, String(err && err.stack || err));
  process.exit(1);
});
