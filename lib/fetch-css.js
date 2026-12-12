const penthouse = require('penthouse');
const fs = require('fs');
const path = require('path');

// Use the Puppeteer build that Penthouse itself depends on.
const puppeteer = require(require.resolve('puppeteer', {
  paths: [path.dirname(require.resolve('penthouse'))]
}));

const penthouseOptions = JSON.parse(process.argv[2]);

const STDOUT_FD = 1;
const STDERR_FD = 2;

// Penthouse's default launch passes --ignore-certificate-errors and
// ignoreHTTPSErrors: true, so we launch Chromium ourselves with certificate
// verification left on and hand that browser to Penthouse.
const BROWSER_LAUNCH_ARGS = ['--disable-setuid-sandbox', '--no-sandbox'];

let browserPromise = null;

function getBrowser() {
  if (!browserPromise) {
    browserPromise = puppeteer.launch({
      args: BROWSER_LAUNCH_ARGS,
      ignoreHTTPSErrors: false,
      defaultViewport: {
        width: penthouseOptions.width || 1300,
        height: penthouseOptions.height || 900
      }
    });
  }
  return browserPromise;
}

async function closeBrowser() {
  if (!browserPromise) {
    return;
  }
  try {
    const browser = await browserPromise;
    await browser.close();
  } catch (e) {
    // nothing left to clean up
  }
}

const options = Object.assign({}, penthouseOptions, {
  puppeteer: Object.assign({}, penthouseOptions.puppeteer, { getBrowser: getBrowser })
});

penthouse(options).then(async function(criticalCss) {
  await closeBrowser();
  fs.writeSync(STDOUT_FD, criticalCss);
}).catch(async function(err) {
  await closeBrowser();
  fs.writeSync(STDERR_FD, String(err));
  process.exit(1);
});
