import assert from 'node:assert/strict'
import test from 'node:test'
import { savedTitleFilters, titleFilterBuilder } from '../../assets/js/title_filter.mjs'

const builder = (...args) =>
  Object.defineProperties(
    titleFilterBuilder(...args),
    Object.getOwnPropertyDescriptors(savedTitleFilters())
  )

test('the title and description filters do not copy each other', () => {
  const state = builder('^a', '^b')
  state.target = 'description'
  state.regex = '^c'
  assert.deepEqual(state.regexes, { title: '^a', description: '^c' })
  assert.equal(state.subject(), 'Description')

  state.target = 'title'
  assert.equal(state.regex, '^a')
})

test('a stored filter asks which field to load into', () => {
  const filter = { id: 1, name: 'Bikes', regex: 'bike' }
  const state = builder('^a', '')
  state.requestLoad(filter)
  assert.equal(state.choosingId, 1)
  assert.deepEqual(state.regexes, { title: '^a', description: '' })

  state.loadFilter(filter, 'description')
  assert.equal(state.choosingId, null)
  assert.deepEqual(state.regexes, { title: '^a', description: 'bike' })
  assert.deepEqual(state.loadedIds, { title: null, description: 1 })
  assert.equal(state.target, 'description')
})

test('saving is stopped by a conflict in the filter that is not being edited', () => {
  const state = builder('', '(?i)^(?=.*bike)(?!.*(?:bike)).*$')
  assert.equal(state.preventSaveOnConflict(), true)
  assert.equal(state.target, 'description')
})
