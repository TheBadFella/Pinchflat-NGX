// Run against test/support/other_sites_ui_fixture.exs with the installed browser-axi CLI.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdirSync } from 'node:fs'
import { join } from 'node:path'

const base = new URL(process.env.OTHER_SITES_UI_BASE_URL)
assert(['127.0.0.1', 'localhost'].includes(base.hostname), 'Use the disposable loopback fixture')
const browser = process.env.OTHER_SITES_UI_BROWSER_CLI || 'chrome-devtools-axi'
const artifacts = process.env.OTHER_SITES_UI_ARTIFACTS
const profilePicker = 'button[aria-controls="other-sites-profile-options"]'

function viewport(width) {
  execFileSync(browser, ['emulate', '--viewport', `${width}x1000x1`], { env: process.env })
}

function screenshot(name) {
  if (!artifacts) return
  mkdirSync(artifacts, { recursive: true })
  execFileSync(browser, ['screenshot', join(artifacts, `${name}.png`)], { env: process.env })
}

async function click(label) {
  const escaped = label.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
  const match = (await page.snapshot()).match(new RegExp(`uid=(\\S+) button "${escaped}"`))
  assert(match, `Missing button: ${label}`)
  await page.click(`@${match[1]}`)
}

async function checkLayout(selectors, width) {
  const measured = await page.eval(() => ({
    overflow: document.documentElement.scrollWidth > innerWidth + 1,
    controls: [
      ...document.querySelectorAll(
        '#other-sites-url, #other-sites-fetch, button[aria-controls="other-sites-profile-options"], #other-sites-download, #paste_url_input, #paste_url_resolve_button, #close-paste-url-button'
      )
    ].map((element) => {
      const r = element.getBoundingClientRect()
      return {
        selector: element.id
          ? `#${element.id}`
          : `button[aria-controls="${element.getAttribute('aria-controls')}"]`,
        width: r.width,
        height: r.height,
        left: r.left,
        right: r.right
      }
    })
  }))
  assert(!measured.overflow, `Horizontal overflow at ${width}px`)
  for (const selector of selectors) {
    const control = measured.controls.find((control) => control.selector === selector)
    assert(control, `Missing ${selector}`)
    assert(control.width >= 44 && control.height >= 44, `Small target: ${JSON.stringify(control)}`)
    assert(
      control.left >= -1 && control.right <= width + 1,
      `Clipped control: ${JSON.stringify(control)}`
    )
  }
}

for (const width of [320, 390, 768, 1440]) {
  viewport(width)
  await page.open(new URL('/other_websites', base).href)
  await page.wait(200)
  assert(
    await page.eval(() =>
      document
        .querySelector('button[aria-controls="other-sites-profile-options"]')
        .textContent.includes('A media profile with a long name')
    ),
    'Synthetic fixture missing'
  )
  await checkLayout(['#other-sites-url', '#other-sites-fetch', profilePicker], width)
  assert(
    await page.eval(() => {
      const empty = document.querySelector('#other-sites-empty')
      return Boolean(empty) && empty.textContent.includes('Paste a video link')
    }),
    'Empty state missing'
  )
  screenshot(`other-sites-empty-${width}`)
  await click('Media profile')
  await page.wait(150)
  assert(
    await page.eval(() => {
      const menu = document.querySelector('#other-sites-profile-options')
      const { left, right } = menu.getBoundingClientRect()
      return menu.checkVisibility() && left >= 0 && right <= innerWidth
    }),
    `Profile menu is missing or clipped at ${width}px`
  )
  screenshot(`other-sites-profile-${width}`)
  await page.press('Escape')
  assert(
    await page.eval(
      () => document.activeElement?.getAttribute('aria-controls') === 'other-sites-profile-options'
    )
  )

  await page.fill('#other-sites-url', 'https://peertube.tv/w/ui-fixture')
  await page.wait(150)
  await page.press('Enter')
  await page.wait(150)
  screenshot(`other-sites-loading-${width}`)
  await page.wait(1000)
  assert((await page.snapshot()).includes('A long example video title'), 'Preview missing')
  assert(
    await page.eval(() => !document.querySelector('#other-sites-empty')),
    'Empty state should hide when preview is shown'
  )
  await checkLayout(['#other-sites-download', '#other-sites-url', profilePicker], width)
  screenshot(`other-sites-preview-${width}`)
  await page.eval(() =>
    document.querySelector('#other-sites-download').scrollIntoView({ block: 'center' })
  )
  screenshot(`other-sites-download-${width}`)

  await page.fill('#other-sites-url', 'https://peertube.tv/w/fail')
  await page.wait(150)
  assert(
    await page.eval(() => !document.querySelector('#other-sites-preview')),
    'Stale preview remains'
  )
  await page.press('Enter')
  await page.wait(1000)
  assert(
    await page.eval(() => Boolean(document.querySelector('#other-sites-error'))),
    'Fetch failure not shown'
  )
  screenshot(`other-sites-error-${width}`)

  await page.fill('#other-sites-url', 'https://peertube.tv/w/missing-date')
  await page.wait(150)
  await page.press('Enter')
  await page.wait(1000)
  assert(
    await page.eval(() => document.querySelector('#other-sites-download')?.disabled),
    'Missing date allows a download'
  )
  await page.eval(() =>
    document.querySelector('#other-sites-download').scrollIntoView({ block: 'center' })
  )
  screenshot(`other-sites-missing-date-${width}`)

  await page.open(new URL('/sources', base).href)
  await page.wait(200)
  await click('Quick Download')
  await page.wait(200)
  assert(await page.eval(() => location.pathname === '/sources'), 'Quick Download navigated away')
  assert(
    await page.eval(() => document.title.includes('Sources')),
    'Quick Download changed the page title'
  )
  assert(
    await page.eval(() => Boolean(document.querySelector('#paste-url-dialog'))),
    'Popup missing'
  )
  await checkLayout(
    ['#paste_url_input', '#paste_url_resolve_button', '#close-paste-url-button'],
    width
  )
  screenshot(`sources-quick-download-${width}`)
  await page.press('Escape')
  await page.wait(250)
  assert(
    await page.eval(
      () =>
        !document.querySelector('#paste-url-dialog') &&
        document.activeElement.id === 'sources-quick-download'
    ),
    'Popup did not close or return focus'
  )

  await page.open(new URL('/browse', base).href)
  await page.wait(200)
  await click('Paste URL')
  await page.wait(200)
  await checkLayout(['#paste_url_input', '#paste_url_resolve_button'], width)
  screenshot(`browse-paste-url-${width}`)
  await page.press('Escape')
  await page.wait(250)
  assert(
    await page.eval(() => document.activeElement.id === 'open-paste-url-button'),
    'Browse popup lost focus restoration'
  )
}

await page.open(new URL('/other_websites', base).href)
await page.wait(200)
await page.fill('#other-sites-url', 'https://peertube.tv/w/ui-fixture')
await page.wait(150)
await page.press('Enter')
await page.wait(1000)
await click('Download video')
await page.wait(250)
assert(
  await page.eval(() => Boolean(document.querySelector('#other-sites-destination'))),
  'Queued video has no destination'
)
screenshot('other-sites-queued-1440')

console.log(
  'PASS: Other Websites empty/loading/preview/error and Sources/Browse dialogs at 320, 390, 768 and 1440px'
)
