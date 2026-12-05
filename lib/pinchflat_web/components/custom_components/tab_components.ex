defmodule PinchflatWeb.CustomComponents.TabComponents do
  @moduledoc false
  use Phoenix.Component

  @doc """
  Takes a list of tabs and renders them in a tabbed layout.
  """
  attr :active_tab, :string, default: nil
  attr :tab_href, :any, default: nil

  slot :tab, required: true do
    attr :id, :string, required: true
    attr :title, :string, required: true
  end

  slot :tab_append, required: false do
    attr :class, :any
  end

  attr :wrap_append, :boolean,
    default: false,
    doc: "moves the tab_append content under the tabs when they don't fit beside it, instead of scrolling the tabs"

  def tabbed_layout(assigns) do
    first_tab_id = hd(assigns.tab).id

    active_tab_id =
      if Enum.any?(assigns.tab, &(&1.id == assigns.active_tab)), do: assigns.active_tab, else: first_tab_id

    active_tab = Enum.find(assigns.tab, &(&1.id == active_tab_id))

    assigns =
      assigns
      |> assign(:active_tab, active_tab)
      |> assign(:active_tab_id, active_tab_id)

    ~H"""
    <div class="w-full">
      <header class={[
        "flex items-center justify-between",
        if(@wrap_append, do: "flex-wrap gap-x-3 gap-y-2", else: "gap-2 border-b border-theme-outline/70")
      ]}>
        <nav
          aria-label="Page sections"
          class={[
            "no-scrollbar flex flex-nowrap gap-3 overflow-x-auto sm:gap-8",
            if(@wrap_append,
              do: "max-w-full shrink-0 grow border-b border-theme-outline/70",
              else: "min-w-0 flex-1"
            )
          ]}
          x-data="{
            restored: null,
            revealTab(tab) {
              this.$el.scrollLeft += tab.getBoundingClientRect().left - this.$el.getBoundingClientRect().left;
            },
            scroller() {
              return this.$el.closest('.overflow-y-auto') || document.scrollingElement;
            },
            // Tabs are full page loads: keep the reader's place when switching between them.
            rememberScroll(event) {
              const link = event.target.closest('a[href]');
              if (!link || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey) return;
              const url = new URL(link.href);
              const current = this.scroller().scrollTop;
              // Carry the requested position across a shorter tab until the reader scrolls.
              const top = this.restored?.actual === current ? this.restored.requested : current;
              try {
                sessionStorage.setItem('tabScroll', JSON.stringify({ path: url.pathname + url.search, top }));
              } catch (_) {}
            },
            restoreScroll() {
              try {
                const saved = JSON.parse(sessionStorage.getItem('tabScroll') || 'null');
                sessionStorage.removeItem('tabScroll');
                if (saved && saved.path === location.pathname + location.search) {
                  const scroller = this.scroller();
                  scroller.scrollTop = saved.top;
                  this.restored = { requested: saved.top, actual: scroller.scrollTop };
                }
              } catch (_) {}
            }
          }"
          x-init="$nextTick(() => { restoreScroll(); revealTab($el.querySelector('[aria-current=page]')) })"
          x-on:click="rememberScroll($event)"
          x-on:resize.window.debounce.100ms="revealTab($el.querySelector('[aria-current=page]'))"
          x-on:focusin="revealTab($event.target)"
        >
          <.link
            :for={tab <- @tab}
            href={tab_href(@tab_href, tab.id)}
            aria-current={if tab.id == @active_tab_id, do: "page"}
            class={[
              "shrink-0 border-b-2 py-4 text-sm font-medium transition md:text-base",
              "text-theme-on-surface-muted hover:text-theme-on-surface",
              if(tab.id == @active_tab_id,
                do: "border-theme-primary text-theme-primary",
                else: "border-transparent"
              )
            ]}
          >
            <span>{tab.title}</span>
          </.link>
        </nav>

        <div
          :if={@tab_append != []}
          class={[
            "flex min-w-0 shrink-0 items-center justify-end gap-3",
            @wrap_append && "ml-auto",
            Enum.map(@tab_append, & &1[:class])
          ]}
        >
          {render_slot(@tab_append)}
        </div>
      </header>

      <div class="mt-4 min-h-60 overflow-x-auto">
        <div :if={@active_tab} class="font-medium leading-relaxed">{render_slot(@active_tab)}</div>
      </div>
    </div>
    """
  end

  defp tab_href(nil, _tab_id), do: "#"
  defp tab_href(tab_href, tab_id) when is_function(tab_href, 1), do: tab_href.(tab_id)
end
