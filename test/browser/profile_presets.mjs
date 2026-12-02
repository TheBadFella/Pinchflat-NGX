// Uses the existing disposable source_actions_ui_fixture.exs and its manifest.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdirSync, readFileSync } from 'node:fs'
import { join } from 'node:path'

const base = new URL(process.env.SOURCE_ACTIONS_UI_BASE_URL)
assert(['127.0.0.1', 'localhost'].includes(base.hostname), 'Use the disposable loopback fixture')
const fixture = JSON.parse(readFileSync(process.env.SOURCE_ACTIONS_UI_FIXTURES, 'utf8'))
const browser = process.env.SOURCE_ACTIONS_UI_BROWSER_CLI || 'chrome-devtools-axi'
const artifacts = process.env.SOURCE_ACTIONS_UI_ARTIFACTS

function screenshot(name) {
  if (!artifacts) return
  mkdirSync(artifacts, { recursive: true })
  execFileSync(browser, ['screenshot', join(artifacts, `${name}.png`)], { env: process.env })
}

async function choose(id, value) {
  await page.click(`button[aria-controls="${id}-options"]`)
  await page.wait(100)
  await page.click(`#${id}-options [data-value="${value}"]`)
  await page.wait(100)
}

await page.open(new URL('/media_profiles/new', base).href)
for (const width of [320, 390, 768, 1440]) {
  execFileSync(browser, ['emulate', '--viewport', `${width}x1000x1`], { env: process.env })
  for (const [screen, path] of [
    ['new', '/media_profiles/new'],
    ['edit', `/media_profiles/${fixture.profile_id}/edit`]
  ]) {
    await page.open(new URL(path, base).href)
    await page.wait(150)
    const initial = await page.eval(() => ({
      disabled: document.querySelector('#profile-preset-picker > div > div > button').disabled,
      name: document.querySelector('#media_profile_name').value
    }))
    assert(initial.disabled, 'Load must be disabled before choosing a preset')
    screenshot(`presets-${screen}-empty-${width}`)

    for (const [preset, name, resolution, subtitles] of [
      ['media_center', 'TV Shows', '1080p', true],
      ['audio', 'Music', 'audio', false],
      ['archiving', 'Archiving', '2160p', true],
      ['default', 'Default', '1080p', true]
    ]) {
      await choose('media_profile_preset', preset)
      const picked = await page.eval(() => ({
        disabled: document.querySelector('#profile-preset-picker > div > div > button').disabled,
        name: document.querySelector('#media_profile_name').value,
        label: document.querySelector('button[aria-controls="media_profile_preset-options"]')
          .textContent
      }))
      assert(!picked.disabled, `Load remains disabled for ${preset} on ${screen} at ${width}px`)
      if (preset === 'media_center')
        assert.equal(picked.name, initial.name, 'Selection must not load yet')
      assert(picked.label.trim().length > 0, 'Selected label is missing')
      assert(
        await page.eval(() => {
          const buttons = [
            document.querySelector('button[aria-controls="media_profile_preset-options"]'),
            document.querySelector('#profile-preset-picker > div > div > button')
          ]
          return buttons.every((button) => {
            const r = button.getBoundingClientRect()
            return r.left >= 0 && r.right <= innerWidth && r.width >= 44 && r.height >= 44
          })
        }),
        `Preset controls clipped or below 44px on ${screen} at ${width}px`
      )
      screenshot(`presets-${screen}-${preset}-selected-${width}`)
      await page.eval(() =>
        document.querySelector('#profile-preset-picker > div > div > button').click()
      )
      await page.wait(150)
      const loaded = await page.eval(() => ({
        disabled: document.querySelector('#profile-preset-picker > div > div > button').disabled,
        name: document.querySelector('#media_profile_name').value,
        resolution: document.querySelector('#media_profile_preferred_resolution').value,
        subtitles: document.querySelector('#media_profile_download_subs').checked,
        output: document.querySelector('#media_profile_output_path_template').value,
        overflow: document.documentElement.scrollWidth > innerWidth + 1
      }))
      assert.equal(loaded.name, name)
      assert.equal(loaded.resolution, resolution)
      assert.equal(loaded.subtitles, subtitles)
      assert(loaded.output.endsWith('.{{ ext }}'))
      if (preset === 'media_center') assert(loaded.output.startsWith('/shows/'))
      assert(loaded.disabled, 'Loading must clear the selection')
      assert(!loaded.overflow, `Horizontal overflow on ${screen} at ${width}px`)
    }

    // Escape returns focus to the trigger without loading a preset.
    await page.eval(() => {
      const trigger = document.querySelector('button[aria-controls="media_profile_preset-options"]')
      trigger.focus()
      trigger.click()
    })
    await page.wait(100)
    assert(
      await page.eval(() => {
        const menu = document.querySelector('#media_profile_preset-options')
        const r = menu.getBoundingClientRect()
        return menu.checkVisibility() && r.left >= 0 && r.right <= innerWidth
      }),
      `Preset menu clipped on ${screen} at ${width}px`
    )
    screenshot(`presets-${screen}-expanded-${width}`)
    await page.press('Escape')
    assert(
      await page.eval(
        () =>
          document.activeElement?.getAttribute('aria-controls') === 'media_profile_preset-options'
      )
    )
    screenshot(`presets-${screen}-loaded-${width}`)
  }
}

// A second caller must update its Alpine-dependent UI as well as its submitted value.
await page.open(new URL('/sources/new', base).href)
await page.wait(150)
await choose('source_source_type', 'video')
assert(
  await page.eval(() => !document.querySelector('#source-indexing').checkVisibility()),
  'Video selection must hide indexing options'
)
await choose('source_source_type', 'channel')
assert(
  await page.eval(() => document.querySelector('#source-indexing').checkVisibility()),
  'Channel selection must restore indexing options'
)
console.log(
  'PASS: preset selection, loading, reselection, keyboard escape and shared source-type binding'
)
