#!/usr/bin/env python3
"""Screenshots of the web UI for the README (desktop and phone), from a running server with a
finished merge. Needs Playwright (pip install playwright; playwright install chromium).

    scripts/web_screenshots.py http://localhost:8090 "2024/05 Trip" IMG_0001.CR3 [job id]
"""
import asyncio, json, sys, urllib.parse, urllib.request
from playwright.async_api import async_playwright

base, folder, first = sys.argv[1].rstrip('/'), sys.argv[2], sys.argv[3]
job = sys.argv[4] if len(sys.argv) > 4 else next(j['spec']['id'] for j in json.load(urllib.request.urlopen(base + '/api/jobs')) if j['status'] == 'done')
out = 'docs/screenshots'
q = urllib.parse.quote
burst = f"{base}/#/burst?folder={q(folder, safe='')}&first={q(first, safe='')}"
library = f"{base}/#/library/" + '/'.join(q(p) for p in folder.split('/'))

async def shot(browser, url, path, w, h, dpr, before=None, wait=2500):
    ctx = await browser.new_context(viewport={'width': w, 'height': h}, device_scale_factor=dpr, has_touch=w < 600)
    page = await ctx.new_page()
    await page.goto(url)
    await page.wait_for_timeout(1500)
    if before:
        await before(page)
    await page.wait_for_timeout(wait)
    await page.screenshot(path=f'{out}/{path}')
    await ctx.close()
    print('wrote', path)

async def main():
    async with async_playwright() as p:
        kw = {'args': ['--no-sandbox']}
        try:
            b = await p.chromium.launch(executable_path='/usr/bin/google-chrome', **kw)
        except Exception:
            b = await p.chromium.launch(**kw)
        async def hundred(page):
            await page.click("[data-z='1']")
        await shot(b, burst, 'web-burst.png', 1440, 900, 1)
        await shot(b, f'{base}/#/job/{job}', 'web-result.png', 1440, 900, 1, hundred, 4000)
        await shot(b, library, 'web-library-phone.png', 390, 844, 2)
        await shot(b, f'{base}/#/merges', 'web-merges-phone.png', 390, 844, 2)
        await shot(b, f'{base}/#/job/{job}', 'web-result-phone.png', 390, 844, 2, hundred, 4000)
        await b.close()

asyncio.run(main())
