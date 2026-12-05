// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import 'phoenix_html'
// Establish Phoenix Socket and LiveView configuration.
import { Socket } from 'phoenix'
import { LiveSocket } from 'phoenix_live_view'
import topbar from '../vendor/topbar'
import Alpine from 'alpinejs'
import './alpine_helpers'
import { datePicker } from './date_picker.mjs'
import { responsiveDialog } from './responsive_dialog.mjs'
import { browseSearch } from './browse_search.mjs'
import { commandPalette } from './command_palette.mjs'
import { savedTitleFilters, titleFilterBuilder } from './title_filter.mjs'
import { installTooltips, keepOpenTooltip } from './tooltips.mjs'
import { countdown } from './countdown.mjs'

window.Alpine = Alpine
Alpine.data('countdown', countdown)
window.pinchflatDatePicker = datePicker
window.pinchflatTitleFilterBuilder = titleFilterBuilder
window.pinchflatSavedTitleFilters = savedTitleFilters
Alpine.start()
installTooltips()

const serviceWorkerUrl = document.body?.dataset.serviceWorker
if (serviceWorkerUrl && 'serviceWorker' in navigator && window.isSecureContext) {
  navigator.serviceWorker.register(serviceWorkerUrl).catch(() => {})
}

let csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute('content')
let liveSocket = new LiveSocket(document.body.dataset.socketPath, Socket, {
  params: { _csrf_token: csrfToken },
  dom: {
    onBeforeElUpdated(from, to) {
      keepOpenTooltip(from, to)

      if (from._x_dataStack) {
        window.Alpine.clone(from, to)
      }
    }
  },
  hooks: {
    ResponsiveDialog: responsiveDialog,
    // Sends a layout picked outside the LiveView, from the window event named in data-event.
    LayoutListener: {
      mounted() {
        this.onLayout = (event) => this.pushEvent('view_change', { view: event.detail.view })
        window.addEventListener(this.el.dataset.event, this.onLayout)
      },
      destroyed() {
        window.removeEventListener(this.el.dataset.event, this.onLayout)
      }
    },
    BrowseSearch: browseSearch,
    CommandPalette: commandPalette,
    'supress-enter-submission': {
      mounted() {
        this.el.addEventListener('keypress', (event) => {
          if (event.key === 'Enter') {
            event.preventDefault()
          }
        })
      }
    }
  }
})

// Show progress bar on live navigation and form submits
topbar.config({ barColors: { 0: '#29d' }, shadowColor: 'rgba(0, 0, 0, .3)' })
window.addEventListener('phx:page-loading-start', (_info) => topbar.show(300))
window.addEventListener('phx:page-loading-stop', (_info) => topbar.hide())

// connect if there are any LiveViews on the page
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket
