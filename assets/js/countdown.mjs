// Counts down to an ISO 8601 time as "45 secs", "12 mins", "2 hrs" or "3 days", rounded to one
// unit like SourceHTML.time_until_label/2. `due` turns true once the time has passed.
export function timeUntilLabel(seconds) {
  const unit = (count, name) => `${count} ${name}${count === 1 ? '' : 's'}`
  const minutes = Math.round(seconds / 60)
  const hours = Math.round(seconds / 3600)

  if (seconds < 60) return unit(seconds, 'sec')
  if (minutes < 60) return unit(minutes, 'min')
  if (hours < 24) return unit(hours, 'hr')
  return unit(Math.round(seconds / 86400), 'day')
}

export function countdown(target) {
  return {
    due: !target,
    label: '',
    init() {
      if (!target) return
      const at = Date.parse(target)
      const tick = () => {
        const seconds = Math.max(Math.floor((at - Date.now()) / 1000), 0)
        this.due = seconds === 0
        this.label = timeUntilLabel(seconds)
        if (this.due) clearInterval(this.timer)
      }
      tick()
      this.timer = setInterval(tick, 1000)
    },
    destroy() {
      clearInterval(this.timer)
    }
  }
}
