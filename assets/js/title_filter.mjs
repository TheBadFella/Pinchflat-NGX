// Title filter builder for the source form.
//
// Turns three lists of plain words (any / all / none), each with its own "whole words" and
// "match case" switches, into the regex that the title filter field stores, and reads that
// regex back into the lists when a source is edited. Regexes it cannot read (anything
// hand-written) are left alone and flagged as `custom`.
//
// The regex has to work in both databases: SQLite (sqlean regexp_like, PCRE-style) and
// Postgres (`~`, ARE syntax):
// - Postgres reads `\b` as a backspace, not a word boundary, so word edges are written as
//   lookarounds that both understand.
// - Postgres only accepts a case option at the very start of the regex, as `(?i)`. When every
//   list ignores case the regex starts with `(?i)`. When the lists differ, the lists that ignore
//   case spell each letter as a pair instead, the letter as typed first (`[Ss]`, `[tT]`), so
//   the lists read back exactly as they were entered.
// - In a Postgres database with the plain C locale, `(?i)` only ignores case for A-Z, so letters
//   outside A-Z (Cyrillic, Greek, accented letters...) are always spelled as pairs (`[оО]`).
// - Both databases treat `\w` as any Unicode letter, digit or underscore, so word edges work
//   for non-Latin words. The builder decides where edges go with the same Unicode rule.
const WORD_START = '(?<!\\w)'
const WORD_END = '(?!\\w)'
const WORD_CHAR = /[\p{L}\p{N}_]/u
const LISTS = ['any', 'all', 'none']

export const defaultOptions = () => ({
  any: { whole: true, matchCase: false },
  all: { whole: true, matchCase: false },
  none: { whole: true, matchCase: false }
})

export const escapeRegex = (text) => text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')

// 'a, "b, c", d' -> ['a', 'b, c', 'd']  (commas inside double quotes are kept)
export const splitTerms = (text) => {
  const out = []
  let current = ''
  let quoted = false

  for (const char of text) {
    if (char === '"') {
      quoted = !quoted
    } else if (char === ',' && !quoted) {
      out.push(current)
      current = ''
    } else {
      current += char
    }
  }
  out.push(current)

  return out.map((term) => term.trim()).filter((term) => term.replace(/\*/g, '').length > 0)
}

// The other case of a letter, or null when it has none (or changes length, like ß -> SS)
const otherCase = (char) => {
  const other = char === char.toLowerCase() ? char.toUpperCase() : char.toLowerCase()
  return other !== char && other.length === 1 && char.length === 1 ? other : null
}

const isCased = (char) => otherCase(char) !== null

// Spells letters as [typed, other case]. `ascii` false leaves A-Z to a leading (?i).
const spellCaseless = (text, ascii) =>
  text.replace(/\p{L}/gu, (char) => {
    const other = otherCase(char)
    if (!other || (!ascii && char.charCodeAt(0) < 128)) return char
    return '[' + char + other + ']'
  })

// One search term -> regex. "*" is a wildcard; whole-word marks the word edges of the term.
// spell: 'all' spells every letter (no (?i) in this regex), 'nonAscii' only letters outside A-Z
// (the regex starts with (?i)), null spells nothing (the list matches capital letters).
const termToRegex = (raw, whole, spell = null) => {
  let body = raw.split('*').map(escapeRegex).join('.*')
  if (spell) body = spellCaseless(body, spell === 'all')
  const chars = [...raw]
  const isWordChar = (char) => whole && WORD_CHAR.test(char)
  return (
    (isWordChar(chars[0]) ? WORD_START : '') +
    body +
    (isWordChar(chars[chars.length - 1]) ? WORD_END : '')
  )
}

// The same regex for JavaScript, whose \w only covers A-Z, digits and underscore
const toJsWordEdges = (source) =>
  source.split(WORD_START).join('(?<![\\p{L}\\p{N}_])').split(WORD_END).join('(?![\\p{L}\\p{N}_])')

// state: { any, all, none, options: { any: { whole, matchCase }, all: ..., none: ... } }
//   all  -> every one must appear     (?=.*A)(?=.*B)
//   any  -> at least one must appear  (?=.*(?:A|B))
//   none -> none may appear           (?!.*(?:A|B))
export const buildRegex = (state) => {
  const { any, all, none, options } = state
  const used = LISTS.filter((key) => state[key].length > 0)
  if (used.length === 0) return ''

  const allCaseless = used.every((key) => !options[key].matchCase)
  const spellFor = (key) => (options[key].matchCase ? null : allCaseless ? 'nonAscii' : 'all')
  const toRegex = (key) => (term) => termToRegex(term, options[key].whole, spellFor(key))
  const parts = []

  all.forEach((term) => parts.push('(?=.*' + toRegex('all')(term) + ')'))
  if (any.length) parts.push('(?=.*(?:' + any.map(toRegex('any')).join('|') + '))')
  if (none.length) parts.push('(?!.*(?:' + none.map(toRegex('none')).join('|') + '))')

  return (allCaseless ? '(?i)' : '') + '^' + parts.join('') + '.*$'
}

// Reads back a regex written by buildRegex. Also reads the older single-option form and `\b`
// word edges (SQLite only), which are rewritten in the current form on the next change.
// Returns null for any other regex.
export const parseRegex = (regex) => {
  let rest = (regex || '').trim()
  if (!rest) return { any: [], all: [], none: [], options: defaultOptions() }

  const caselessPrefix = rest.startsWith('(?i)')
  if (caselessPrefix) rest = rest.slice(4)
  if (rest[0] !== '^' || !rest.endsWith('.*$')) return null
  rest = rest.slice(1, -3)

  const result = { any: [], all: [], none: [], options: defaultOptions() }
  const stats = Object.fromEntries(
    LISTS.map((key) => [key, { edges: 0, bounded: 0, plain: 0, spelled: 0 }])
  )
  let i = 0
  let anyGroups = 0

  // Reads one term, counting its word edges and how its letters are written
  const readTerm = (stat) => {
    let term = ''
    while (i < rest.length && rest[i] !== '|' && rest[i] !== ')') {
      const char = rest[i]
      const edge = [WORD_START, WORD_END].find((token) => rest.startsWith(token, i))
      const spelled = rest.slice(i, i + 4).match(/^\[(\p{L})(\p{L})\]$/u)
      if (edge) {
        stat.bounded++
        i += edge.length
      } else if (
        spelled &&
        spelled[1] !== spelled[2] &&
        spelled[1].toLowerCase() === spelled[2].toLowerCase()
      ) {
        stat.spelled++
        term += spelled[1] // the letter as it was typed comes first
        i += 4
      } else if (char === '\\') {
        const next = rest[i + 1]
        if (next === undefined) return null
        if (next === 'b') {
          stat.bounded++
          i += 2
          continue
        }
        if (/[a-zA-Z0-9]/.test(next)) return null // \d, \w ... not ours
        term += next
        i += 2
      } else if (char === '.' && rest[i + 1] === '*') {
        term += '*'
        i += 2
      } else if ('([{}]+?^$.'.includes(char)) {
        return null
      } else {
        if (isCased(char)) stat.plain++
        term += char
        i++
      }
    }
    return term
  }

  while (i < rest.length) {
    let negated
    if (rest.startsWith('(?=.*', i)) negated = false
    else if (rest.startsWith('(?!.*', i)) negated = true
    else return null
    i += 5

    const grouped = rest.startsWith('(?:', i)
    if (grouped) i += 3
    const key = negated ? 'none' : grouped ? 'any' : 'all'
    if (key === 'any' && ++anyGroups > 1) return null
    const stat = stats[key]

    for (;;) {
      const term = readTerm(stat)
      if (!term) return null
      result[key].push(term)
      const chars = [...term]
      if (WORD_CHAR.test(chars[0])) stat.edges++
      if (WORD_CHAR.test(chars[chars.length - 1])) stat.edges++
      if (grouped && rest[i] === '|') {
        i++
        continue
      }
      break
    }

    if (grouped) {
      if (rest[i] !== ')') return null
      i++
    }
    if (rest[i] !== ')') return null
    i++
  }

  for (const key of LISTS) {
    const stat = stats[key]
    // Without (?i), a list that ignores case spells every letter, so spelled and plain letters
    // together never come from the builder. With (?i), letters outside A-Z are spelled.
    if (!caselessPrefix && stat.spelled > 0 && stat.plain > 0) return null

    result.options[key].whole = stat.edges === 0 ? true : stat.bounded > 0
    result.options[key].matchCase = caselessPrefix ? false : stat.spelled === 0 && stat.plain > 0
  }
  return result
}

// Contradictions between the word lists: a NONE word that is always found in a text that
// has one of the ALL or ANY words, under each list's case and whole-word settings. With
// "Whole words only" on for NONE, "asd" is not found in "asdf", so that pair is not a
// conflict. A pair only counts when it clashes for every text the word could appear in:
// a "*" is tried as nothing, a space and a letter; a word matched without whole words is
// tried with letters around it; a word that ignores case is tried in upper and lower case
// when NONE matches capital letters.
const WILDCARD_FILLS = ['', ' ', 'x']

const quote = (term) => '\u201c' + term + '\u201d'

const titleVariants = (term, options, noneOptions) => {
  const filled = WILDCARD_FILLS.map((fill) => term.split('*').join(fill))
  const cased =
    !options.matchCase && noneOptions.matchCase
      ? filled.flatMap((text) => [text, text.toLowerCase(), text.toUpperCase()])
      : filled
  return options.whole ? cased : cased.flatMap((text) => [text, 'x' + text + 'x'])
}

export const findConflicts = ({ any, all, none, options }) => {
  const conflicts = []

  for (const blocked of none) {
    const matcher = new RegExp(
      toJsWordEdges(termToRegex(blocked, options.none.whole)),
      options.none.matchCase ? 'u' : 'iu'
    )
    const alwaysFound = (key) => (term) =>
      titleVariants(term, options[key], options.none).every((text) => matcher.test(text))

    for (const term of all.filter(alwaysFound('all'))) {
      conflicts.push({
        list: 'all',
        term,
        blocked,
        message:
          quote(term) +
          ' has to appear, but NONE skips everything with ' +
          quote(blocked) +
          ', so nothing can match this filter.'
      })
    }
    for (const term of any.filter(alwaysFound('any'))) {
      conflicts.push({
        list: 'any',
        term,
        blocked,
        message:
          quote(term) +
          ' is one of the ANY words, but NONE skips everything with ' +
          quote(blocked) +
          ', so that word can never lead to a match.'
      })
    }
  }

  return conflicts
}

// Alpine state for the builder. Merge it into the component that owns `regexes`, the values of
// the real title and description filter fields. `regex` is the one being edited. Builder edits
// write it; edits to its field are read back into the lists.
export const titleFilterBuilder = (
  initialRegex = '',
  initialDescriptionRegex = '',
  initialOperator = 'or'
) => ({
  regexes: { title: initialRegex, description: initialDescriptionRegex },
  operator: initialOperator,
  target: 'title',
  terms: { any: [], all: [], none: [] },
  options: defaultOptions(),
  custom: false,
  builtRegex: null,

  // Set when a save was stopped because of conflicts, so the page can point at them
  conflictsBlockedSave: false,

  init() {
    this.readRegex()
    this.$watch('regex', () => {
      // Our own writes come back through this watcher; only hand edits are read back
      if (this.regex !== this.builtRegex) this.readRegex()
    })

    // Saving the source with a contradictory filter is stopped until the conflict is fixed
    this.$el?.closest('form')?.addEventListener(
      'submit',
      (event) => {
        if (!this.preventSaveOnConflict()) return
        event.preventDefault()
        event.stopImmediatePropagation()
      },
      true
    )
  },

  get regex() {
    return this.regexes[this.target]
  },

  set regex(value) {
    this.regexes[this.target] = value
  },

  subject() {
    return this.target === 'description' ? 'Description' : 'Title'
  },

  hasFilter() {
    return this.regexes.title.trim() !== '' || this.regexes.description.trim() !== ''
  },

  conflictsIn(target) {
    const parsed = parseRegex(this.regexes[target])
    return parsed ? findConflicts(parsed) : []
  },

  conflicts() {
    return this.conflictsIn(this.target)
  },

  // Returns true when there are conflicts, after opening the group and showing them
  preventSaveOnConflict(targets = ['title', 'description']) {
    const conflicting = targets.filter((target) => this.conflictsIn(target).length > 0)
    if (conflicting.length === 0) return false

    if (!conflicting.includes(this.target)) this.target = conflicting[0]
    this.conflictsBlockedSave = true
    const group = this.$el?.closest('details')
    if (group) group.open = true
    this.$nextTick?.(() => this.$refs?.conflicts?.scrollIntoView({ block: 'center' }))
    return true
  },

  readRegex() {
    const parsed = parseRegex(this.regex)
    if (parsed) {
      this.terms = { any: parsed.any, all: parsed.all, none: parsed.none }
      this.options = parsed.options
      this.custom = false
    } else {
      this.terms = { any: [], all: [], none: [] }
      this.options = defaultOptions()
      this.custom = this.regex.trim() !== ''
    }
    this.builtRegex = null
  },

  state() {
    return { ...this.terms, options: this.options }
  },

  hasTerms() {
    return Object.values(this.terms).some((list) => list.length > 0)
  },

  writeRegex() {
    // Do not wipe a hand-written regex until the builder has something to put in its place
    if (this.custom && !this.hasTerms()) return

    this.builtRegex = buildRegex(this.state())
    this.regex = this.builtRegex
    this.custom = false
    if (this.conflicts().length === 0) this.conflictsBlockedSave = false
  },

  conflictHint() {
    return this.conflictsBlockedSave
      ? 'Saving was stopped. Remove or change one of the highlighted words, then save again.'
      : 'The source and stored filters cannot be saved until this is fixed.'
  },

  isConflicting(key, term) {
    return this.conflicts().some(
      (conflict) =>
        (conflict.list === key && conflict.term === term) ||
        (key === 'none' && conflict.blocked === term)
    )
  },

  addTerms(key, text) {
    let changed = false
    for (const term of splitTerms(text.replace(/\r?\n/g, ','))) {
      const same = this.options[key].matchCase
        ? (existing) => existing === term
        : (existing) => existing.toLowerCase() === term.toLowerCase()
      if (!this.terms[key].some(same)) {
        this.terms[key].push(term)
        changed = true
      }
    }
    if (changed) this.writeRegex()
  },

  removeTerm(key, index) {
    this.terms[key].splice(index, 1)
    this.writeRegex()
  },

  // Enter or comma adds the word; Backspace on an empty box removes the last one.
  // A comma inside an open "quote" is part of the phrase.
  termKeydown(key, event) {
    const input = event.target
    const openQuote = (input.value.match(/"/g) || []).length % 2 === 1

    if (event.key === 'Enter' || (event.key === ',' && !openQuote)) {
      event.preventDefault() // never submit the form
      this.addTerms(key, input.value)
      input.value = ''
    } else if (event.key === 'Backspace' && !input.value && this.terms[key].length) {
      this.removeTerm(key, this.terms[key].length - 1)
    }
  },

  termBlur(key, event) {
    this.addTerms(key, event.target.value)
    event.target.value = ''
  },

  termPaste(key, event) {
    event.preventDefault()
    this.addTerms(key, (event.clipboardData || window.clipboardData).getData('text'))
  },

  clearFilter() {
    this.conflictsBlockedSave = false
    this.terms = { any: [], all: [], none: [] }
    this.options = defaultOptions()
    this.custom = false
    this.builtRegex = ''
    this.regex = ''
  }
})

const SAVED_FILTERS_PATH = '/sources/title_filters'

const csrfToken = () => document.querySelector('meta[name=csrf-token]')?.content || ''

// Stored title filters live in Pinchflat's database, so every source (and browser) sees the same
// list. Wrap the builder with this: it reads and sets the builder's `regex`.
//
// Loading a stored filter remembers it. When the lists change afterwards, a save bar offers to
// update that stored filter, store the changes as a new one, or discard them. A filter built
// from scratch on this page can be stored as new from the same bar.
export const savedTitleFilters = () => ({
  savedFilters: [],
  saveName: '',
  savedBusy: false,
  savedMessage: '',
  savedError: false,
  // 'list' or 'bar': which part of the page an error belongs to
  messageWhere: 'list',
  confirmDeleteId: null,
  // The name field only shows while storing a new filter
  adding: false,
  loadedIds: { title: null, description: null },
  startRegexes: { title: '', description: '' },
  // The stored filter waiting for a choice between the title and description filter
  choosingId: null,

  async init() {
    for (const target of ['title', 'description']) {
      this.startRegexes[target] = this.regexes[target].trim()
    }
    this.$watch('target', () => this.cancelAdding())

    const data = await this.savedRequest('GET', SAVED_FILTERS_PATH)
    // A source whose filter is a stored one starts with that filter loaded
    for (const target of data ? ['title', 'description'] : []) {
      const start = this.startRegexes[target]
      const match = start && data.filters.find((filter) => filter.regex === start)
      if (match) this.loadedIds[target] = match.id
    }
  },

  get loadedId() {
    return this.loadedIds[this.target]
  },

  set loadedId(id) {
    this.loadedIds[this.target] = id
  },

  // Returns the response data, or null after showing the error
  async savedRequest(method, path, params = null, where = 'list') {
    this.savedBusy = true
    try {
      const response = await fetch(path, {
        method,
        headers: { 'x-csrf-token': csrfToken() },
        body: params ? new URLSearchParams(params) : null
      })
      const data = await response.json()
      if (data.filters) this.savedFilters = data.filters
      if (!response.ok) {
        this.showSavedMessage(data.error || 'That did not work. Try again.', true, where)
        return null
      }
      this.showSavedMessage('')
      return data
    } catch (_error) {
      this.showSavedMessage(
        'Stored filters could not reach Pinchflat-ngx. Check the connection and try again.',
        true,
        where
      )
      return null
    } finally {
      this.savedBusy = false
    }
  },

  showSavedMessage(message, error = false, where = 'list') {
    this.savedMessage = message
    this.savedError = error
    this.messageWhere = where
  },

  loadedFilter() {
    return this.savedFilters.find((filter) => filter.id === this.loadedId) || null
  },

  changedSinceLoaded() {
    const filter = this.loadedFilter()
    return !!filter && this.regex.trim() !== filter.regex
  },

  isUnstoredNewFilter() {
    const regex = this.regex.trim()
    return (
      !this.loadedFilter() &&
      regex !== '' &&
      regex !== this.startRegexes[this.target] &&
      !this.savedFilters.some((filter) => filter.regex === regex)
    )
  },

  showSaveBar() {
    return this.adding || this.changedSinceLoaded() || this.isUnstoredNewFilter()
  },

  saveBarPrompt() {
    if (this.adding) return 'Give the new stored filter a name.'
    return this.loadedFilter()
      ? 'Update the stored filter, store this as a new one, or discard the changes.'
      : 'Store it to use on other sources too.'
  },

  // Stops a contradictory filter from being stored, with the reason shown in the save bar
  blockedByConflict() {
    if (!this.preventSaveOnConflict?.([this.target])) return false
    this.showSavedMessage(
      'This filter contradicts itself. Fix the conflict shown above, then store it.',
      true,
      'bar'
    )
    return true
  },

  requestLoad(filter) {
    this.confirmDeleteId = null
    this.choosingId = filter.id
  },

  loadFilter(filter, target) {
    this.confirmDeleteId = null
    this.choosingId = null
    this.adding = false
    this.showSavedMessage('')
    this.target = target
    this.loadedIds[target] = filter.id
    this.regexes[target] = filter.regex
  },

  discardChanges() {
    const filter = this.loadedFilter()
    if (filter) this.regex = filter.regex
    this.showSavedMessage('')
  },

  async updateLoaded() {
    const filter = this.loadedFilter()
    if (!filter || this.savedBusy || this.blockedByConflict()) return
    await this.savedRequest(
      'PUT',
      SAVED_FILTERS_PATH + '/' + filter.id,
      { regex: this.regex },
      'bar'
    )
  },

  startStoringNew() {
    if (this.blockedByConflict()) return
    this.adding = true
    this.saveName = ''
    this.showSavedMessage('')
  },

  cancelAdding() {
    this.adding = false
    this.saveName = ''
    this.showSavedMessage('')
  },

  async saveFilter() {
    const name = this.saveName.trim()
    if (!name || !this.regex.trim() || this.savedBusy || this.blockedByConflict()) return
    // Storing as new never replaces another stored filter; the server checks this too
    if (this.savedFilters.some((filter) => filter.name === name)) {
      this.showSavedMessage(
        'A stored filter called \u201c' +
          name +
          '\u201d already exists. Choose another name, or load that filter and update it.',
        true,
        'bar'
      )
      return
    }

    const data = await this.savedRequest(
      'POST',
      SAVED_FILTERS_PATH,
      { name, regex: this.regex },
      'bar'
    )
    if (data) {
      this.loadedId = data.filter.id
      this.cancelAdding()
    }
  },

  deleteLabel(filter) {
    return (
      (this.confirmDeleteId === filter.id ? 'Confirm delete of ' : 'Delete stored filter ') +
      filter.name
    )
  },

  // The first click asks for confirmation; the second deletes
  async deleteFilter(filter) {
    if (this.confirmDeleteId !== filter.id) {
      this.confirmDeleteId = filter.id
      return
    }

    this.confirmDeleteId = null
    const data = await this.savedRequest('DELETE', SAVED_FILTERS_PATH + '/' + filter.id)
    if (!data) return
    for (const target of ['title', 'description']) {
      if (this.loadedIds[target] === filter.id) this.loadedIds[target] = null
    }
  }
})
