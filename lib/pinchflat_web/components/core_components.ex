defmodule PinchflatWeb.CoreComponents do
  @moduledoc """
  Provides core UI components.

  At first glance, this module may seem daunting, but its goal is to provide
  core building blocks for your application, such as modals, tables, and
  forms. The components consist mostly of markup and are well-documented
  with doc strings and declarative assigns. You may customize and style
  them in any way you want, based on your application growth and needs.

  The default components use Tailwind CSS, a utility-first CSS framework.
  See the [Tailwind CSS documentation](https://tailwindcss.com) to learn
  how to customize them or feel free to swap in another framework altogether.

  Icons are provided by [heroicons](https://heroicons.com). See `icon/1` for usage.
  """
  use Phoenix.Component, global_prefixes: ~w(x-)
  use Gettext, backend: PinchflatWeb.Gettext

  alias Phoenix.LiveView.JS
  alias PinchflatWeb.CustomComponents.TextComponents

  @heroicons_dir Path.expand("../../../assets/vendor/heroicons/optimized", __DIR__)
  @simple_icons_dir Path.expand("../../../assets/vendor/simple-icons", __DIR__)
  @hero_outline_paths Path.wildcard(Path.join(@heroicons_dir, "24/outline/*.svg"))
  @hero_solid_paths Path.wildcard(Path.join(@heroicons_dir, "24/solid/*.svg"))
  @hero_mini_paths Path.wildcard(Path.join(@heroicons_dir, "20/solid/*.svg"))
  @simple_icon_paths Path.wildcard(Path.join(@simple_icons_dir, "*.svg"))
  @icon_paths @hero_outline_paths ++ @hero_solid_paths ++ @hero_mini_paths ++ @simple_icon_paths

  for path <- @icon_paths do
    @external_resource path
  end

  @icon_data_uris (
                    load_data_uri = fn path ->
                      svg =
                        path
                        |> File.read!()
                        |> String.replace(~r/\r?\n/, "")
                        |> String.replace("currentColor", "#000")
                        |> Base.encode64()

                      "url(\"data:image/svg+xml;base64,#{svg}\")"
                    end

                    Enum.into(@hero_outline_paths, %{}, fn path ->
                      {"hero-" <> Path.basename(path, ".svg"), load_data_uri.(path)}
                    end)
                    |> Map.merge(
                      Enum.into(@hero_solid_paths, %{}, fn path ->
                        {"hero-" <> Path.basename(path, ".svg") <> "-solid", load_data_uri.(path)}
                      end)
                    )
                    |> Map.merge(
                      Enum.into(@hero_mini_paths, %{}, fn path ->
                        {"hero-" <> Path.basename(path, ".svg") <> "-mini", load_data_uri.(path)}
                      end)
                    )
                    |> Map.merge(
                      Enum.into(@simple_icon_paths, %{}, fn path ->
                        {"si-" <> Path.basename(path, ".svg"), load_data_uri.(path)}
                      end)
                    )
                  )

  @doc """
  Renders a modal.

  ## Examples

      <.modal id="confirm-modal">
        This is a modal.
      </.modal>

  JS commands may be passed to the `:on_cancel` to configure
  the closing/cancel event, for example:

      <.modal id="confirm" on_cancel={JS.navigate(~p"/posts")}>
        This is another modal.
      </.modal>

  """
  attr :id, :string, required: true
  attr :show, :boolean, default: false
  attr :allow_close, :boolean, default: true
  attr :compact, :boolean, default: false, doc: "a narrow dialog with less padding, for short confirmations"
  attr :on_cancel, JS, default: %JS{}
  slot :inner_block, required: true

  def modal(assigns) do
    ~H"""
    <div
      id={@id}
      phx-mounted={@show && reveal_modal(%JS{}, @id)}
      phx-remove={hide_modal(@id)}
      data-cancel={JS.exec(@on_cancel, "phx-remove")}
      class="relative z-99999 hidden"
    >
      <div id={"#{@id}-bg"} class="bg-theme-scrim/80 fixed inset-0 transition-opacity" aria-hidden="true" />
      <div
        class="fixed inset-0 overflow-y-auto"
        aria-labelledby={"#{@id}-title"}
        aria-describedby={"#{@id}-description"}
        role="dialog"
        aria-modal="true"
        tabindex="0"
      >
        <div class="flex min-h-full items-center justify-center">
          <div class={["w-full p-2", if(@compact, do: "max-w-md sm:p-4", else: "max-w-3xl sm:p-6 lg:py-8")]}>
            <div
              id={"#{@id}-container"}
              phx-window-keydown={@allow_close && JS.exec("data-cancel", to: "##{@id}")}
              phx-key="escape"
              phx-click-away={@allow_close && JS.exec("data-cancel", to: "##{@id}")}
              class={[
                "theme-surface-raised relative hidden rounded-m3-lg transition",
                if(@compact, do: "p-6", else: "p-8 sm:p-14")
              ]}
            >
              <.focus_wrap id={"#{@id}-focus-wrap"}>
                <div :if={@allow_close} class={["absolute", if(@compact, do: "top-4 right-4", else: "top-6 right-5")]}>
                  <button
                    phx-click={JS.exec("data-cancel", to: "##{@id}")}
                    type="button"
                    class="-m-3 flex min-h-11 min-w-11 items-center justify-center p-3 opacity-60 transition hover:opacity-100 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-theme-primary/70 focus-visible:ring-offset-2 focus-visible:ring-offset-theme-bg"
                    aria-label={gettext("close")}
                  >
                    <.icon name="hero-x-mark-solid" class="h-5 w-5 text-theme-on-surface" />
                  </button>
                </div>

                <div id={"#{@id}-content"}>{render_slot(@inner_block)}</div>
              </.focus_wrap>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Renders a flash notice as a toast: a small card that floats over the page
  (inside a `theme-toast-stack`) instead of pushing it down. Confirmations fade
  after 5 seconds and errors after 10; hovering or focusing the toast pauses the
  countdown. `persist` keeps it up until it is closed or hidden by `phx-*` JS.

  ## Examples

      <.flash kind={:info} flash={@flash} />
      <.flash kind={:info} dismiss_after={10_000}>Download queued</.flash>
  """
  attr :id, :string, doc: "the optional id of flash container"
  attr :flash, :map, default: %{}, doc: "the map of flash messages to display"
  attr :title, :string, default: nil
  attr :kind, :atom, values: [:info, :error], doc: "used for styling and flash lookup"
  attr :dismiss_after, :integer, default: nil, doc: "milliseconds before it fades; defaults by kind"
  attr :persist, :boolean, default: false, doc: "stay until closed; used by the connection notices"
  attr :rest, :global, doc: "the arbitrary HTML attributes to add to the flash container"

  slot :inner_block, doc: "the optional inner block that renders the flash message"

  def flash(%{persist: true} = assigns) do
    assigns = assign_new(assigns, :id, fn -> "flash-#{assigns.kind}" end)

    ~H"""
    <div id={@id} role="alert" class="pointer-events-auto w-full" {@rest}>
      <.toast_card kind={@kind} title={@title} close={hide("##{@id}")}>{render_slot(@inner_block)}</.toast_card>
    </div>
    """
  end

  def flash(assigns) do
    assigns =
      assigns
      |> assign_new(:id, fn -> "flash-#{assigns.kind}" end)
      |> assign(:dismiss_after, assigns.dismiss_after || if(assigns.kind == :error, do: 10_000, else: 5_000))

    ~H"""
    <div
      :if={msg = render_slot(@inner_block) || Phoenix.Flash.get(@flash, @kind)}
      id={@id}
      role={if @kind == :error, do: "alert", else: "status"}
      class="pointer-events-auto w-full"
      x-data={"{ open: true, timer: null, start() { clearTimeout(this.timer); this.timer = setTimeout(() => this.open = false, #{@dismiss_after}) }, pause() { clearTimeout(this.timer) } }"}
      x-show="open"
      x-init="start()"
      x-on:mouseenter="pause()"
      x-on:mouseleave="start()"
      x-on:focusin="pause()"
      x-on:focusout="start()"
      x-transition:enter="transition ease-out duration-200"
      x-transition:enter-start="opacity-0 translate-y-2"
      x-transition:leave="transition ease-in duration-300"
      x-transition:leave-end="opacity-0"
      {@rest}
    >
      <.toast_card kind={@kind} title={@title} close="open = false">{msg}</.toast_card>
    </div>
    """
  end

  attr :kind, :atom, required: true
  attr :title, :string, default: nil
  attr :close, :any, required: true, doc: "an Alpine expression, or a Phoenix.LiveView.JS for persistent notices"
  slot :inner_block, required: true

  defp toast_card(assigns) do
    ~H"""
    <div class={[
      "flex items-start gap-3 rounded-m3-md border border-l-4 border-theme-outline/80 bg-theme-surface-2 p-4 text-theme-on-surface shadow-m3-3",
      @kind == :info && "border-l-theme-success",
      @kind == :error && "border-l-theme-error"
    ]}>
      <.icon
        name={if @kind == :error, do: "hero-exclamation-circle", else: "hero-check-circle"}
        class={"mt-0.5 h-5 w-5 shrink-0 #{if @kind == :error, do: "theme-status-error", else: "theme-status-success"}"}
      />
      <div class="min-w-0 flex-1">
        <p :if={@title} class="text-sm font-semibold">{@title}</p>
        <div class="text-sm text-theme-on-surface-muted">{render_slot(@inner_block)}</div>
      </div>
      <button
        :if={is_binary(@close)}
        type="button"
        aria-label={gettext("close")}
        class="theme-field-action -m-3"
        x-on:click={@close}
      >
        <.icon name="hero-x-mark" class="h-4 w-4" />
      </button>
      <button
        :if={!is_binary(@close)}
        type="button"
        aria-label={gettext("close")}
        class="theme-field-action -m-3"
        phx-click={@close}
      >
        <.icon name="hero-x-mark" class="h-4 w-4" />
      </button>
    </div>
    """
  end

  @doc """
  Shows the page's flash messages as toasts, plus the notices shown while the
  LiveView connection is down.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} class="theme-toast-stack">
      <.flash kind={:info} title="Done" flash={@flash} />
      <.flash kind={:error} title="Something went wrong" flash={@flash} />
      <.flash
        id="client-error"
        kind={:error}
        title="We can't find the internet"
        persist
        phx-disconnected={show(".phx-client-error #client-error")}
        phx-connected={hide("#client-error")}
        hidden
      >
        Attempting to reconnect <.icon name="hero-arrow-path" class="ml-1 h-3 w-3 animate-spin" />
      </.flash>
      <.flash
        id="server-error"
        kind={:error}
        title="Something went wrong"
        persist
        phx-disconnected={show(".phx-server-error #server-error")}
        phx-connected={hide("#server-error")}
        hidden
      >
        Hang in there while we get back on track <.icon name="hero-arrow-path" class="ml-1 h-3 w-3 animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Renders a simple form.

  ## Examples

      <.simple_form for={@form} phx-change="validate" phx-submit="save">
        <.input field={@form[:email]} label="Email"/>
        <.input field={@form[:username]} label="Username" />
        <:actions>
          <.button>Save</.button>
        </:actions>
      </.simple_form>
  """
  attr :for, :any, required: true, doc: "the datastructure for the form"
  attr :as, :any, default: nil, doc: "the server side parameter to collect all input under"

  attr :rest, :global,
    include: ~w(autocomplete name rel action enctype method novalidate target multipart),
    doc: "the arbitrary HTML attributes to apply to the form tag"

  slot :inner_block, required: true
  slot :actions, doc: "the slot for form actions, such as a submit button"

  def simple_form(assigns) do
    ~H"""
    <.form :let={f} for={@for} as={@as} {@rest}>
      {render_slot(@inner_block, f)}
      <div :for={action <- @actions} class="mt-2 flex items-center justify-between gap-6">{render_slot(action, f)}</div>
    </.form>
    """
  end

  @doc """
  Renders an input with label and error messages.

  A `Phoenix.HTML.FormField` may be passed as argument,
  which is used to retrieve the input name, id, and values.
  Otherwise all attributes may be passed explicitly.

  ## Types

  This function accepts all HTML input types, considering that:

    * You may also set `type="select"` to render a `<select>` tag

    * `type="checkbox"` is used exclusively to render boolean values

    * For live file uploads, see `Phoenix.Component.live_file_input/1`

  See https://developer.mozilla.org/en-US/docs/Web/HTML/Element/input
  for more information.

  ## Examples

      <.input field={@form[:email]} type="email" />
      <.input name="my-input" errors={["oh no!"]} />
  """
  attr :id, :any, default: nil
  attr :name, :any
  attr :label, :string, default: nil
  attr :label_class, :string, default: nil
  attr :label_suffix, :string, default: nil
  attr :value, :any
  attr :help, :string, default: nil
  attr :html_help, :boolean, default: false

  attr :type, :string,
    default: "text",
    values: ~w(checkbox color date datetime-local email file hidden month number password
            checkbox_group toggle range radio search select tel text textarea time url week)

  attr :field, Phoenix.HTML.FormField, doc: "a form field struct retrieved from the form, for example: @form[:email]"

  attr :errors, :list, default: []
  attr :checked, :boolean, doc: "the checked flag for checkbox inputs"
  attr :prompt, :string, default: nil, doc: "the prompt for select inputs"
  attr :options, :list, doc: "the options to pass to Phoenix.HTML.Form.options_for_select/2"
  attr :multiple, :boolean, default: false, doc: "the multiple flag for select inputs"
  attr :inputclass, :string, default: ""
  attr :aria_label, :string, default: nil
  attr :align, :string, default: "auto", values: ~w(auto left right)
  attr :fit_menu, :boolean, default: false

  attr :rest, :global, include: ~w(accept autocomplete capture cols disabled form list max maxlength min minlength
                multiple pattern placeholder readonly required rows size step)

  slot :inner_block
  slot :input_append
  slot :input_action, doc: "a field action button shown inside the right edge of a text input"
  slot :field_popover, doc: "a list positioned directly under a text input, such as suggestions to pick from"

  def input(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    assigns
    |> assign(field: nil, id: assigns.id || field.id)
    |> assign(
      :errors,
      if(Phoenix.Component.used_input?(field), do: Enum.map(field.errors, &translate_error(&1)), else: [])
    )
    |> assign_new(:name, fn -> if assigns.multiple, do: field.name <> "[]", else: field.name end)
    |> assign_new(:value, fn -> field.value end)
    |> input()
  end

  def input(%{type: "checkbox"} = assigns) do
    assigns =
      assign_new(assigns, :checked, fn ->
        Phoenix.HTML.Form.normalize_value("checkbox", assigns[:value])
      end)

    ~H"""
    <div>
      <label class="flex min-h-11 items-center gap-4 text-sm leading-6">
        <input
          type="hidden"
          name={@name}
          value="false"
          disabled={rest_attr(@rest, "disabled")}
          x-bind:disabled={rest_attr(@rest, "x-bind:disabled")}
        />
        <input
          type="checkbox"
          id={@id}
          name={@name}
          value="true"
          checked={@checked}
          class={["rounded border-theme-outline bg-theme-surface-2 text-theme-primary focus:ring-0", @inputclass]}
          {@rest}
        /> <span class={@label_class}>{@label}</span>
        <span :if={@label_suffix} class="text-xs text-theme-on-surface-muted">{@label_suffix}</span>
      </label>

      <.help :if={@help}>{if @html_help, do: Phoenix.HTML.raw(@help), else: @help}</.help>

      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  def input(%{type: "checkbox_group"} = assigns) do
    ~H"""
    <div>
      <.label for={@id}>
        {@label}<span :if={@label_suffix} class="text-xs text-theme-on-surface-muted">{@label_suffix}</span>
      </.label>
      <%!-- Ensures the field is submitted (as an empty list) even when no boxes are checked --%>
      <input type="hidden" name={"#{@name}[]"} value="" />
      <section class="grid grid-cols-1 gap-2 md:grid-cols-2 max-w-prose mb-4 ml-1">
        <div :for={{option_name, option_value} <- @options} class="flex min-h-11 items-center">
          <input
            type="checkbox"
            id={"#{@id}-#{option_value}"}
            name={"#{@name}[]"}
            value={option_value}
            checked={option_value in @value}
            class={[
              "h-5 w-5 rounded border-theme-outline bg-theme-surface-2 text-theme-primary ring-offset-0 focus:ring-0 focus:ring-offset-0",
              @inputclass
            ]}
          /> <label for={"#{@id}-#{option_value}"} class="ml-2 cursor-pointer select-none">{option_name}</label>
        </div>
      </section>

      <.help :if={@help}>{if @html_help, do: Phoenix.HTML.raw(@help), else: @help}</.help>

      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  def input(%{type: "toggle"} = assigns) do
    assigns =
      assign_new(assigns, :checked, fn ->
        Phoenix.HTML.Form.normalize_value("checkbox", assigns[:value])
      end)

    ~H"""
    <div id={"#{@id}-wrapper"} class={@label && "mt-5"} data-setting-field>
      <%!-- With a label: one row, label and help on the left, switch on the right. --%>
      <div class={if @label, do: "flex items-start justify-between gap-4", else: "flex flex-col"}>
        <div :if={@label} class="min-w-0 flex-1">
          <label for={@id} class="block cursor-pointer text-sm font-medium text-theme-on-surface">
            {@label} <span :if={@label_suffix} class="text-xs text-theme-on-surface-muted">{@label_suffix}</span>
          </label>
          <.help :if={@help}>{if @html_help, do: Phoenix.HTML.raw(@help), else: @help}</.help>
        </div>

        <label for={@id} class={["theme-switch-target cursor-pointer", @label && "-mt-3 shrink-0"]}>
          <input
            type="hidden"
            name={@name}
            value="false"
            disabled={rest_attr(@rest, "disabled")}
            x-bind:disabled={rest_attr(@rest, "x-bind:disabled")}
          />
          <input
            type="checkbox"
            id={@id}
            name={@name}
            value="true"
            checked={@checked}
            class="peer sr-only"
            aria-label={@aria_label}
            {@rest}
          />
          <div class="theme-switch-track peer-checked:border-theme-primary/70 peer-checked:bg-theme-primary-container peer-disabled:opacity-50 peer-focus-visible:ring-2 peer-focus-visible:ring-theme-primary peer-focus-visible:ring-offset-2 peer-focus-visible:ring-offset-theme-surface">
          </div>

          <div class={[
            "theme-switch-thumb peer-checked:translate-x-6 peer-checked:bg-theme-primary peer-disabled:opacity-80",
            @inputclass
          ]}>
          </div>
        </label>

        <.help :if={!@label && @help}>{if @html_help, do: Phoenix.HTML.raw(@help), else: @help}</.help>
      </div>

      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  def input(%{type: "select"} = assigns) do
    assigns =
      assigns
      |> assign(:value, if(is_boolean(assigns.value), do: to_string(assigns.value), else: assigns.value))
      |> assign(:id, assigns.id || assigns.name)
      |> assign(:select_options, normalize_select_options(assigns.options || []))
      |> assign(:prompt_option, prompt_option(assigns.prompt))
      |> assign(:select_options_json, Phoenix.json_library().encode!(normalize_select_options(assigns.options || [])))
      |> assign(:prompt_json, Phoenix.json_library().encode!(assigns.prompt || ""))
      |> assign(:rest_disabled, rest_attr(assigns.rest, "disabled"))
      |> assign(:rest_x_bind_disabled, rest_attr(assigns.rest, "x-bind:disabled"))
      |> assign(:align, assigns[:align] || "auto")
      |> assign(:align_right_initial, (assigns[:align] || "auto") == "right")

    if assigns.multiple do
      render_native_select(assigns)
    else
      render_custom_select(assigns)
    end
  end

  def input(%{type: "textarea"} = assigns) do
    assigns = assign(assigns, :id, assigns.id || assigns.name)

    ~H"""
    <div>
      <.label for={@id}>
        {@label}<span :if={@label_suffix} class="text-xs text-theme-on-surface-muted">{@label_suffix}</span>
      </.label>

      <div class="theme-field-shell mt-2">
        <textarea
          id={@id}
          name={@name}
          class={[
            "theme-input block min-h-[6rem] w-full rounded-m3-sm px-5 py-3 focus:ring-0 sm:text-sm sm:leading-6",
            @inputclass
          ]}
          {@rest}
        ><%= Phoenix.HTML.Form.normalize_value("textarea", @value) %></textarea>
      </div>

      <.help :if={@help}>{if @html_help, do: Phoenix.HTML.raw(@help), else: @help}</.help>

      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  # All other inputs text, datetime-local, url, password, etc. are handled here...
  def input(assigns) do
    assigns = assign(assigns, :id, assigns.id || assigns.name)

    ~H"""
    <div>
      <.label :if={@label} for={@id}>
        {@label}<span :if={@label_suffix} class="text-xs text-theme-on-surface-muted">{@label_suffix}</span>
      </.label>

      <div class="flex items-center">
        <div class="theme-field-shell">
          <input
            type={@type}
            name={@name}
            id={@id}
            value={Phoenix.HTML.Form.normalize_value(@type, @value)}
            class={[
              "theme-input w-full rounded-m3-sm px-5 py-3 font-normal",
              "outline-none transition disabled:cursor-default disabled:opacity-50",
              @input_action != [] && "pr-14",
              @inputclass
            ]}
            {@rest}
          />
          <div :if={@input_action != []} class="absolute inset-y-0 right-1 z-10 flex items-center">
            {render_slot(@input_action)}
          </div>
          {render_slot(@field_popover)}
        </div>
        {render_slot(@input_append)}
      </div>

      <.help :if={@help}>{if @html_help, do: Phoenix.HTML.raw(@help), else: @help}</.help>

      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  defp render_native_select(assigns) do
    ~H"""
    <div>
      <.label :if={@label} for={@id}>
        {@label}<span :if={@label_suffix} class="text-xs text-theme-on-surface-muted">{@label_suffix}</span>
      </.label>

      <div class="flex">
        <div class="theme-field-shell">
          <select
            id={@id}
            name={@name}
            class={[
              "theme-input theme-select relative z-20 w-full rounded-m3-sm py-2.5 pl-4 pr-10 outline-none transition",
              "disabled:cursor-not-allowed disabled:opacity-50",
              @inputclass
            ]}
            multiple={@multiple}
            {@rest}
          >
            <option :if={@prompt} value="">{@prompt}</option>
            {Phoenix.HTML.Form.options_for_select(@options, @value)}
          </select>
        </div>
        {render_slot(@inner_block)}
      </div>

      <.help :if={@help}>{if @html_help, do: Phoenix.HTML.raw(@help), else: @help}</.help>

      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  defp render_custom_select(assigns) do
    custom_select_data = """
    {
      open: false,
      openUpwards: false,
      alignRight: #{assigns.align_right_initial},
      alignMode: '#{assigns.align}',
      menuHeight: 288,
      options: #{assigns.select_options_json},
      prompt: #{assigns.prompt_json},
      selectedValue: '',
      selectedLabel: '',
      positionMenu() {
        const anchor = this.$refs.trigger.parentElement.getBoundingClientRect()
        const viewport = window.visualViewport
        const viewportTop = viewport?.offsetTop || 0
        const headerBottom = document.querySelector('header')?.getBoundingClientRect().bottom || 0
        const top = Math.max(viewportTop, headerBottom) + 8
        const bottom = viewportTop + (viewport?.height || window.innerHeight) - 8
        const below = Math.max(0, bottom - anchor.bottom - 8)
        const above = Math.max(0, anchor.top - top - 8)
        this.openUpwards = below < Math.min(288, above)
        this.menuHeight = Math.min(288, this.openUpwards ? above : below)

        if (this.alignMode === 'right') {
          this.alignRight = true
        } else if (this.alignMode === 'left') {
          this.alignRight = false
        } else {
          const container = this.$el.closest('main, [class*="overflow"]') || document.body
          const containerRight = container.getBoundingClientRect().right
          const viewportWidth = viewport?.width || window.innerWidth || document.documentElement.clientWidth
          const rightEdge = Math.min(containerRight, viewportWidth)
          this.alignRight = (anchor.left + 220 > rightEdge - 8) || (rightEdge - anchor.right < 80)
        }
      },
      syncFromInput() {
        this.selectedValue = `${this.$refs.input.value ?? ''}`
        const match = this.options.find(option => option.value === this.selectedValue)
        this.selectedLabel = match ? match.label : ''
      },
      selectOption(value) {
        if (this.$refs.input.disabled) return
        this.$refs.input.value = value
        this.syncFromInput()
        this.open = false
        this.$refs.trigger.focus()
        this.$refs.input.dispatchEvent(new Event('input', { bubbles: true }))
        this.$refs.input.dispatchEvent(new Event('change', { bubbles: true }))
      },
      init() {
        this.syncFromInput()
        this.$watch('open', value => value && this.positionMenu())
        const model = Array.from(this.$refs.input.attributes).find(attr => attr.name.startsWith('x-model'))
        if (model) this.$watch(model.value, () => this.$nextTick(() => this.syncFromInput()))
      }
    }
    """

    assigns = assign(assigns, :custom_select_data, custom_select_data)

    ~H"""
    <div>
      <.label :if={@label} for={@id}>
        {@label}<span :if={@label_suffix} class="text-xs text-theme-on-surface-muted">{@label_suffix}</span>
      </.label>

      <div class="flex">
        <div
          class={["theme-field-shell relative isolate min-w-0", select_shell_width(@inputclass)]}
          x-data={@custom_select_data}
          x-init="init()"
          x-effect={"if (#{@rest_x_bind_disabled || "false"} || #{!!@rest_disabled}) open = false"}
          x-on:click.outside="open = false"
          x-on:keydown.escape.prevent.stop="open = false; $refs.trigger.focus()"
          x-on:resize.window="if (open) positionMenu()"
          x-on:scroll.window.capture="if (open) positionMenu()"
          x-bind:class="open ? 'theme-field-shell-active z-[90]' : 'z-10'"
        >
          <input
            x-ref="input"
            type="hidden"
            id={@id}
            name={@name}
            value={@value}
            {@rest}
            x-on:input="syncFromInput()"
            x-on:change="syncFromInput()"
          />
          <button
            x-ref="trigger"
            type="button"
            class={[
              "theme-input flex w-full items-center gap-2.5 rounded-m3-sm px-4 py-2.5 text-left outline-none transition",
              "disabled:cursor-not-allowed disabled:opacity-50",
              @inputclass
            ]}
            x-on:click="if (!$refs.input.disabled) open = !open"
            x-on:keydown.escape.prevent="open = false"
            x-bind:aria-expanded="open"
            aria-label={@aria_label}
            aria-haspopup="listbox"
            aria-controls={"#{@id}-options"}
            x-bind:disabled={@rest_x_bind_disabled}
            disabled={@rest_disabled}
          >
            <span
              class="truncate"
              x-bind:class="selectedLabel ? 'text-theme-on-surface' : 'text-theme-on-surface-muted'"
              x-text="selectedLabel || prompt"
            ></span>
            <.icon
              name="hero-chevron-down"
              class="h-4 w-4 shrink-0 text-theme-on-surface-muted transition duration-200"
              x-bind:class="open ? 'rotate-180 text-theme-primary' : ''"
            />
          </button>

          <div
            x-cloak
            x-show="open"
            x-transition.scale.duration.120ms
            id={"#{@id}-options"}
            class={[
              "theme-select-menu absolute z-[100] flex flex-col p-2",
              if(@fit_menu, do: "w-full", else: "min-w-[12rem] w-max max-w-xs")
            ]}
            x-bind:class="(openUpwards ? 'bottom-full mb-2 ' : 'top-full mt-2 ') + (alignRight ? 'right-0' : 'left-0')"
            x-bind:style="{ maxHeight: menuHeight + 'px' }"
            role="listbox"
          >
            <div class="theme-select-options min-h-0 overflow-y-auto">
              <button
                :if={@prompt_option}
                type="button"
                class="theme-select-option flex min-h-11 w-full items-center rounded-m3-sm px-4 py-2.5 text-left text-sm transition hover:border-theme-outline hover:bg-theme-surface-3 hover:text-theme-on-surface"
                x-bind:class="selectedValue === '' ? 'bg-theme-primary-container text-theme-on-primary-container' : 'theme-select-option-default'"
                x-on:click="selectOption('')"
              >
                <span class={["min-w-0 flex-1", if(@fit_menu, do: "wrap-anywhere", else: "whitespace-nowrap")]}>
                  {@prompt_option.label}
                </span>
              </button>

              <button
                :for={option <- @select_options}
                type="button"
                data-value={option.value}
                class="theme-select-option flex min-h-11 w-full items-center justify-between gap-3 rounded-m3-sm pl-4 pr-3.5 py-2.5 text-left text-sm transition hover:border-theme-outline hover:bg-theme-surface-3 hover:text-theme-on-surface"
                x-bind:class={"selectedValue === '#{option.value}' ? 'bg-theme-primary-container text-theme-on-primary-container' : 'theme-select-option-default'"}
                x-on:click="selectOption($el.dataset.value)"
              >
                <span class={["min-w-0 flex-1", if(@fit_menu, do: "wrap-anywhere", else: "whitespace-nowrap")]}>
                  {option.label}
                </span>
                <.icon
                  name="hero-check"
                  class="ml-2 h-4 w-4 shrink-0 text-theme-primary"
                  x-show={"selectedValue === '#{option.value}'"}
                />
              </button>
            </div>
          </div>
        </div>
        {render_slot(@inner_block)}
      </div>

      <.help :if={@help}>{if @html_help, do: Phoenix.HTML.raw(@help), else: @help}</.help>

      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  @doc """
  Renders help text.
  """
  slot :inner_block, required: true

  def help(assigns) do
    ~H"""
    <p class="mt-1 text-sm leading-5 text-theme-on-surface-muted">{render_slot(@inner_block)}</p>
    """
  end

  @doc """
  Renders a label.
  """
  attr :for, :string, default: nil
  slot :inner_block, required: true

  def label(assigns) do
    ~H"""
    <label for={@for} class="mt-5 mb-2 inline-block text-sm font-medium text-theme-on-surface">
      {render_slot(@inner_block)}
    </label>
    """
  end

  @doc """
  Generates a generic error message.
  """
  slot :inner_block, required: true

  def error(assigns) do
    ~H"""
    <p class="mt-1 mb-5 flex gap-3 text-md leading-6 text-theme-error">
      <.icon name="hero-exclamation-circle-mini" class="mt-0.5 h-5 w-5 flex-none" /> {render_slot(@inner_block)}
    </p>
    """
  end

  @doc """
  Renders a header with title.
  """
  attr :class, :string, default: nil

  slot :inner_block, required: true
  slot :subtitle
  slot :actions

  def old_header(assigns) do
    ~H"""
    <header class={[@actions != [] && "flex items-center justify-between gap-6", @class]}>
      <div>
        <h1 class="text-lg font-semibold leading-8 text-theme-on-surface">{render_slot(@inner_block)}</h1>

        <p :if={@subtitle != []} class="mt-2 text-sm leading-6 text-theme-on-surface-muted">{render_slot(@subtitle)}</p>
      </div>

      <div class="flex-none">{render_slot(@actions)}</div>
    </header>
    """
  end

  @doc ~S"""
  Renders a table with generic styling.

  ## Examples

      <.old_table id="users" rows={@users}>
        <:col :let={user} label="id"><%= user.id %></:col>
        <:col :let={user} label="username"><%= user.username %></:col>
      </.old_table>
  """
  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :row_id, :any, default: nil, doc: "the function for generating the row id"
  attr :row_click, :any, default: nil, doc: "the function for handling phx-click on each row"

  attr :row_item, :any,
    default: &Function.identity/1,
    doc: "the function for mapping each row before calling the :col and :action slots"

  slot :col, required: true do
    attr :label, :string
  end

  slot :action, doc: "the slot for showing user actions in the last table column"

  def old_table(assigns) do
    assigns =
      with %{rows: %Phoenix.LiveView.LiveStream{}} <- assigns do
        assign(assigns, row_id: assigns.row_id || fn {id, _item} -> id end)
      end

    ~H"""
    <table class="w-[40rem] mt-11 sm:w-full">
      <thead class="text-sm text-left leading-6 text-theme-on-surface-muted">
        <tr>
          <th :for={col <- @col} class="p-0 pb-4 pr-6 font-normal">{col[:label]}</th>

          <th :if={@action != []} class="relative p-0 pb-4"><span class="sr-only">{gettext("Actions")}</span></th>
        </tr>
      </thead>

      <tbody
        id={@id}
        phx-update={match?(%Phoenix.LiveView.LiveStream{}, @rows) && "stream"}
        class="relative divide-y divide-theme-outline/60 border-t border-theme-outline/70 text-sm leading-6 text-theme-on-surface"
      >
        <tr :for={row <- @rows} id={@row_id && @row_id.(row)} class="group transition hover:bg-theme-surface-2">
          <td
            :for={{col, i} <- Enum.with_index(@col)}
            phx-click={@row_click && @row_click.(row)}
            class={["relative p-0", @row_click && "hover:cursor-pointer"]}
          >
            <div class="block py-4 pr-6">
              <span class="absolute -inset-y-px right-0 -left-4 group-hover:bg-theme-surface-2 sm:rounded-l-xl" />
              <span class={["relative", i == 0 && "font-semibold text-theme-on-surface"]}>
                {render_slot(col, @row_item.(row))}
              </span>
            </div>
          </td>

          <td :if={@action != []} class="relative w-14 p-0">
            <div class="relative whitespace-nowrap py-4 text-right text-sm font-medium">
              <span class="absolute -inset-y-px -right-4 left-0 group-hover:bg-theme-surface-2 sm:rounded-r-xl" />
              <span
                :for={action <- @action}
                class="relative ml-4 font-semibold leading-6 text-theme-on-surface hover:text-theme-primary"
              >
                {render_slot(action, @row_item.(row))}
              </span>
            </div>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  @doc """
  Renders a data list.

  ## Examples

      <.list>
        <:item title="Title"><%= @post.title %></:item>
        <:item title="Views"><%= @post.views %></:item>
      </.list>
  """
  slot :item, required: true do
    attr :title, :string, required: true
  end

  def list(assigns) do
    ~H"""
    <div class="mt-2 mb-14">
      <dl class="-my-4 divide-y divide-theme-outline/70">
        <div :for={item <- @item} class="flex gap-4 py-4 text-sm leading-6 sm:gap-8">
          <dt class="w-1/4 flex-none text-theme-on-surface">{item.title}</dt>

          <dd class="text-theme-on-surface">{render_slot(item)}</dd>
        </div>
      </dl>
    </div>
    """
  end

  @doc """
  Renders a data list from a given map. Used in development to
  quickly show the attributes of a database record.
  """
  attr :map, :map, required: true

  def list_items_from_map(assigns) do
    attrs =
      Enum.filter(assigns.map, fn
        {_, %{__struct__: s}} when s not in [Date, DateTime] ->
          false

        {_, [%{__meta__: _} | _]} ->
          false

        _ ->
          true
      end)
      |> Enum.map(fn
        {k, v} when is_list(v) -> {k, format_list_value(v)}
        rest -> rest
      end)

    assigns = assign(assigns, iterable_attributes: attrs)

    ~H"""
    <ul>
      <li :for={{k, v} <- @iterable_attributes} class="mb-2 w-full lg:w-2/3 [overflow-wrap:anywhere]">
        <strong>{k}:</strong>
        <code class="mx-0.5 inline-block p-0.5 font-mono text-sm text-theme-on-surface-muted">
          <%= if is_binary(v) && URI.parse(v).scheme && URI.parse(v).scheme =~ "http" do %>
            <TextComponents.inline_link href={v}>{v}</TextComponents.inline_link>
          <% else %>
            {v}
          <% end %>
        </code>
      </li>
    </ul>
    """
  end

  @doc """
  Renders a back navigation link.

  ## Examples

      <.back href={~p"/posts"}>Back to posts</.back>
  """
  attr :href, :any, required: true
  slot :inner_block, required: true

  def back(assigns) do
    ~H"""
    <div class="mt-16">
      <.link href={@href} class="text-sm font-semibold leading-6 text-theme-on-surface transition hover:text-theme-primary">
        <.icon name="hero-arrow-left-solid" class="h-3 w-3" /> {render_slot(@inner_block)}
      </.link>
    </div>
    """
  end

  @doc """
  Renders a [Heroicon](https://heroicons.com).

  Heroicons come in three styles – outline, solid, and mini.
  By default, the outline style is used, but solid and mini may
  be applied by using the `-solid` and `-mini` suffix.

  You can customize the size and colors of the icons by setting
  width, height, and background color classes.

  Icons are loaded from `assets/vendor/heroicons` and `assets/vendor/simple-icons`
  and rendered with CSS masks, so they no longer depend on Tailwind plugin-generated classes.

  ## Examples

      <.icon name="hero-x-mark-solid" />
      <.icon name="hero-arrow-path" class="ml-1 w-3 h-3 animate-spin" />
  """
  attr :name, :string, required: true
  attr :class, :string, default: nil
  attr :rest, :global

  def icon(assigns) do
    assigns =
      assign(assigns, :style_attr, icon_style(assigns.name))

    ~H"""
    <span class={["h-5 w-5", @class, "inline-block align-middle"]} data-icon={@name} style={@style_attr} {@rest} />
    """
  end

  ## JS Commands

  def show(js \\ %JS{}, selector) do
    JS.show(js,
      to: selector,
      transition: {
        "transition-all transform ease-out duration-300",
        "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95",
        "opacity-100 translate-y-0 sm:scale-100"
      }
    )
  end

  def hide(js \\ %JS{}, selector) do
    JS.hide(js,
      to: selector,
      time: 200,
      transition: {
        "transition-all transform ease-in duration-200",
        "opacity-100 translate-y-0 sm:scale-100",
        "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"
      }
    )
  end

  # For click handlers: remembers the clicked element so hide_modal/2 can return focus to it.
  def show_modal(js \\ %JS{}, id) when is_binary(id) do
    js
    |> JS.push_focus()
    |> reveal_modal(id)
  end

  # For server-rendered modals shown on mount. push_focus would record the modal itself there,
  # so the element that opened it must call JS.push_focus() in its own click handler instead.
  defp reveal_modal(js, id) do
    js
    |> JS.show(to: "##{id}")
    |> JS.show(
      to: "##{id}-bg",
      transition: {"transition-all transform ease-out duration-300", "opacity-0", "opacity-100"}
    )
    |> show("##{id}-container")
    |> JS.add_class("overflow-hidden", to: "body")
    |> JS.focus_first(to: "##{id}-content")
  end

  def hide_modal(js \\ %JS{}, id) do
    js
    |> JS.hide(
      to: "##{id}-bg",
      transition: {"transition-all transform ease-in duration-200", "opacity-100", "opacity-0"}
    )
    |> hide("##{id}-container")
    |> JS.hide(to: "##{id}", transition: {"block", "block", "hidden"})
    |> JS.remove_class("overflow-hidden", to: "body")
    |> JS.pop_focus()
  end

  @doc """
  Translates an error message using gettext.
  """
  def translate_error({msg, opts}) do
    # When using gettext, we typically pass the strings we want
    # to translate as a static argument:
    #
    #     # Translate the number of files with plural rules
    #     dngettext("errors", "1 file", "%{count} files", count)
    #
    # However the error messages in our forms and APIs are generated
    # dynamically, so we need to translate them by calling Gettext
    # with our gettext backend as first argument. Translations are
    # available in the errors.po file (as we use the "errors" domain).
    if count = opts[:count] do
      Gettext.dngettext(PinchflatWeb.Gettext, "errors", msg, msg, count, opts)
    else
      Gettext.dgettext(PinchflatWeb.Gettext, "errors", msg, opts)
    end
  end

  @doc """
  Translates the errors for a field from a keyword list of errors.
  """
  def translate_errors(errors, field) when is_list(errors) do
    for {^field, {msg, opts}} <- errors, do: translate_error({msg, opts})
  end

  defp format_list_value(values) do
    Enum.map_join(values, ", ", &format_list_value_element/1)
  end

  defp format_list_value_element(nil), do: "nil"
  defp format_list_value_element(value) when is_binary(value), do: value
  defp format_list_value_element(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp format_list_value_element(values) when is_list(values), do: "[" <> format_list_value(values) <> "]"
  defp format_list_value_element(value), do: inspect(value)

  defp normalize_select_options(options) do
    Enum.map(options, fn
      {label, value} -> %{label: to_string(label), value: to_string(value)}
      label -> %{label: to_string(label), value: to_string(label)}
    end)
  end

  defp prompt_option(nil), do: nil
  defp prompt_option(prompt), do: %{label: prompt}

  defp select_shell_width(inputclass) do
    widths = inputclass |> String.split() |> Enum.filter(&String.match?(&1, ~r/(^|:)(w-|min-w-|max-w-)/))
    if widths == [], do: "w-full", else: Enum.join(widths, " ")
  end

  defp rest_attr(rest, attr_name) do
    Enum.find_value(rest, fn
      {^attr_name, value} ->
        value

      {key, value} ->
        if is_atom(key) and Atom.to_string(key) == attr_name, do: value

      _ ->
        nil
    end)
  end

  defp icon_style(name) do
    data_uri = icon_data_uri(name)

    Enum.join(
      [
        "display:inline-block",
        "vertical-align:middle",
        "background-color:currentColor",
        "-webkit-mask-repeat:no-repeat",
        "mask-repeat:no-repeat",
        "-webkit-mask-position:center",
        "mask-position:center",
        "-webkit-mask-size:contain",
        "mask-size:contain",
        "-webkit-mask-image:#{data_uri}",
        "mask-image:#{data_uri}"
      ],
      ";"
    )
  end

  defp icon_data_uri(name) do
    case Map.fetch(@icon_data_uris, name) do
      {:ok, data_uri} -> data_uri
      :error -> raise ArgumentError, "unknown icon #{inspect(name)}"
    end
  end

  @doc """
  Renders an ordered codec preference list backed by a hidden form field.

  Every supported codec is listed once with a checkbox, so a codec cannot be
  added twice. Ticked codecs, in the order shown, are serialized as a
  comma-separated string into the hidden input named after the form field.
  Unticked codecs follow in yt-dlp's own order. Rows reorder by dragging or with
  the Move up / Move down buttons, which keep the list keyboard accessible.
  """
  attr :field, Phoenix.HTML.FormField, required: true
  attr :legend, :string, required: true
  attr :kind, :atom, required: true, values: [:video, :audio]
  attr :help, :string, default: nil

  def ordered_codec_list(assigns) do
    tokens =
      assigns.field.value
      |> Pinchflat.Settings.CodecPreferences.parse()
      |> Pinchflat.Settings.CodecPreferences.canonical_tokens(assigns.kind)

    assigns =
      assign(assigns,
        errors: codec_field_errors(assigns.field),
        rows: codec_rows(assigns.kind, tokens)
      )

    ~H"""
    <fieldset id={"#{@field.id}-list"} class="mt-5" x-data={ordered_codec_list_state(@rows, @kind)}>
      <legend class="mb-2 text-sm font-medium text-theme-on-surface">{@legend}</legend>
      <input type="hidden" id={@field.id} name={@field.name} x-bind:value="serialized()" />

      <ol class="relative flex flex-col gap-1.5">
        <template x-for="(row, index) in rows" x-bind:key="row.codec">
          <li x-on:dragover.prevent="dropTarget = index" x-on:drop.prevent="drop(index)">
            <div
              class="flex min-h-11 items-center gap-2 rounded-m3-sm border px-2"
              x-bind:class="[
                row.on ? 'border-theme-outline bg-theme-surface-2' : 'border-theme-outline/40',
                dragging !== null && 'pointer-events-none motion-safe:transition-transform',
                dragging === index && (dropTarget === index || dropTarget === null ? 'opacity-50' : 'opacity-0')
              ]"
              x-bind:style="previewOffset(index, $el.parentElement)"
            >
              <span
                draggable="true"
                class="hidden cursor-grab items-center self-stretch px-1 text-theme-on-surface-muted sm:flex"
                title="Drag to reorder"
                x-on:dragstart="dragging = index; $event.dataTransfer.effectAllowed = 'move'"
                x-on:dragend="dragging = null; dropTarget = null"
              >
                <.icon name="hero-bars-3" class="h-5 w-5" />
              </span>
              <label class="flex min-h-11 min-w-0 flex-1 cursor-pointer items-center gap-3 text-sm">
                <input
                  type="checkbox"
                  class="h-4 w-4 shrink-0 accent-theme-primary"
                  x-bind:id={"'#{@field.id}-' + row.codec"}
                  x-model="row.on"
                />
                <span
                  class="w-5 shrink-0 text-right font-mono text-xs text-theme-on-surface-muted"
                  x-text="row.on ? rank(index) + '.' : ''"
                ></span>
                <span class="min-w-0" x-bind:class="row.on ? 'text-theme-on-surface' : 'text-theme-on-surface-muted'">
                  <span x-text="row.name"></span>
                  <span class="hidden text-xs text-theme-on-surface-muted sm:inline" x-text="row.aliases"></span>
                </span>
              </label>
              <button
                type="button"
                class="theme-field-action"
                x-bind:disabled="index === 0"
                x-bind:aria-label="'Move ' + row.label + ' up'"
                x-bind:data-move="row.codec + '-up'"
                x-on:click="move(index, index - 1, 'up')"
              >
                <.icon name="hero-chevron-up" class="h-5 w-5" />
              </button>
              <button
                type="button"
                class="theme-field-action"
                x-bind:disabled="index === rows.length - 1"
                x-bind:aria-label="'Move ' + row.label + ' down'"
                x-bind:data-move="row.codec + '-down'"
                x-on:click="move(index, index + 1, 'down')"
              >
                <.icon name="hero-chevron-down" class="h-5 w-5" />
              </button>
            </div>
          </li>
        </template>
      </ol>

      <div class="mt-2 flex flex-wrap items-center gap-x-4 gap-y-2">
        <p class="text-sm text-theme-on-surface-muted" x-show="!rows.some((row) => row.on)">
          Nothing ticked: yt-dlp's default sorting, or your custom options, choose the codec.
        </p>
        <button
          type="button"
          class="theme-outline-button inline-flex min-h-11 items-center rounded-m3-sm px-4 text-sm font-medium"
          x-on:click="reset()"
        >
          Reset to yt-dlp order
        </button>
      </div>

      <.help :if={@help}>{@help}</.help>
      <.error :for={msg <- @errors}>{msg}</.error>
    </fieldset>
    """
  end

  defp codec_field_errors(field) do
    if Phoenix.Component.used_input?(field) do
      Enum.map(field.errors, &translate_error/1)
    else
      []
    end
  end

  # Ticked codecs in their saved order, then the rest in yt-dlp's order.
  defp codec_rows(kind, tokens) do
    labels = Map.new(codec_select_options(kind), &{&1.value, &1.label})
    native = kind |> Pinchflat.Settings.CodecPreferences.families() |> Enum.map(&to_string/1)
    ticked = Enum.filter(tokens, &Map.has_key?(labels, &1))

    Enum.map(ticked ++ Enum.reject(native, &(&1 in ticked)), fn codec ->
      [name, aliases] = String.split(labels[codec], " (", parts: 2)
      %{codec: codec, label: labels[codec], name: name, aliases: "(" <> aliases, on: codec in ticked}
    end)
  end

  defp codec_select_options(:video) do
    [
      %{value: "avc", label: "AVC / H.264 (avc, avc1)"},
      %{value: "vp9", label: "VP9 (vp9, vp09)"},
      %{value: "av1", label: "AV1 (av1, av01)"},
      %{value: "hevc", label: "HEVC / H.265 (hevc, h265)"},
      %{value: "vp8", label: "VP8 (vp8)"},
      %{value: "mp4v", label: "MPEG-4 Visual (mp4v, h263)"}
    ]
  end

  defp codec_select_options(:audio) do
    [
      %{value: "m4a", label: "M4A / AAC in MP4 (m4a, aac, mp4a)"},
      %{value: "opus", label: "Opus (opus)"},
      %{value: "vorbis", label: "Vorbis (vorbis, ogg)"},
      %{value: "mp3", label: "MP3 (mp3)"},
      %{value: "flac", label: "FLAC (flac)"},
      %{value: "wav", label: "WAV / AIFF (wav, aiff)"},
      %{value: "ac3", label: "AC-3 / DTS (ac3, dts)"},
      %{value: "eac3", label: "E-AC-3 (eac3)"},
      %{value: "ac4", label: "AC-4 (ac4)"}
    ]
  end

  defp ordered_codec_list_state(rows, kind) do
    native = kind |> Pinchflat.Settings.CodecPreferences.families() |> Enum.map(&to_string/1)

    state = """
    {
      rows: #{Jason.encode!(rows)},
      dragging: null,
      dropTarget: null,
      serialized() {
        return this.rows.filter((row) => row.on).map((row) => row.codec).join(',');
      },
      rank(index) {
        return this.rows.slice(0, index + 1).filter((row) => row.on).length;
      },
      move(from, to, direction) {
        if (to < 0 || to >= this.rows.length) { return; }
        const [row] = this.rows.splice(from, 1);
        this.rows.splice(to, 0, row);
        if (!direction) { return; }
        // Moving the row re-inserts its buttons, which drops focus: put it back.
        setTimeout(() => {
          const button = this.$root.querySelector(`[data-move="${row.codec}-${direction}"]`);
          const other = this.$root.querySelector(`[data-move="${row.codec}-${direction === 'up' ? 'down' : 'up'}"]`);
          (button && !button.disabled ? button : other)?.focus();
        });
      },
      previewOffset(index, row) {
        if (this.dragging === null || this.dropTarget === null) return {};
        let neighbor;
        if (index > this.dragging && index <= this.dropTarget) neighbor = row.previousElementSibling;
        if (index < this.dragging && index >= this.dropTarget) neighbor = row.nextElementSibling;
        if (!neighbor) return {};
        return { transform: 'translateY(' + (neighbor.offsetTop - row.offsetTop) + 'px)' };
      },
      drop(index) {
        if (this.dragging !== null && this.dragging !== index) { this.move(this.dragging, index); }
        this.dragging = null;
        this.dropTarget = null;
      },
      reset() {
        const order = #{Jason.encode!(native)};
        this.rows.forEach((row) => { row.on = false; });
        this.rows.sort((a, b) => order.indexOf(a.codec) - order.indexOf(b.codec));
      }
    }
    """

    String.trim(state)
  end
end
