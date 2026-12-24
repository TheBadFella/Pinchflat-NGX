defmodule PinchflatWeb.CustomComponents.ButtonComponents do
  @moduledoc false
  use Phoenix.Component, global_prefixes: ~w(x-)

  alias PinchflatWeb.CoreComponents
  alias PinchflatWeb.CustomComponents.TextComponents

  @doc """
  Render a button or button-styled navigation link adhering to the 44px standard sizing contract.

  ## Examples

      <.button>
        Save
      </.button>

      <.button variant="outline" href={~p"/sources"}>
        Cancel
      </.button>
  """
  attr :variant, :string,
    default: "primary",
    values: ["primary", "secondary", "outline", "danger", "danger-solid", "warning", "success"]

  attr :color, :string, default: nil
  attr :size, :string, default: "default", values: ["default", "compact", "large"]
  attr :rounding, :string, default: "rounded-m3-sm"
  attr :class, :any, default: ""
  attr :type, :string, default: "submit"
  attr :disabled, :boolean, default: false
  attr :href, :any, default: nil
  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil
  attr :method, :string, default: nil
  attr :name, :string, default: nil
  attr :value, :string, default: nil
  attr :rest, :global, include: ~w(form download target rel)

  slot :inner_block, required: true

  def button(assigns) do
    size_class = button_size_class(assigns.size)
    variant_class = resolve_button_variant(assigns.color, assigns.variant, assigns.class)

    assigns =
      assigns
      |> assign(:size_class, size_class)
      |> assign(:variant_class, variant_class)

    ~H"""
    <%= if (@href || @navigate || @patch) && !@disabled do %>
      <.link
        href={@href}
        navigate={@navigate}
        patch={@patch}
        method={@method}
        class={[
          "theme-button",
          @size_class,
          @rounding,
          @variant_class,
          @class
        ]}
        {@rest}
      >
        {render_slot(@inner_block)}
      </.link>
    <% else %>
      <button
        class={[
          "theme-button",
          @size_class,
          @rounding,
          @variant_class,
          @class
        ]}
        type={@type}
        name={@name}
        value={@value}
        disabled={@disabled}
        {@rest}
      >
        {render_slot(@inner_block)}
      </button>
    <% end %>
    """
  end

  @doc """
  Render a dropdown based off a button adhering to the 44px standard.

  ## Examples

      <.button_dropdown text="Actions">
        <:option>TEST</:option>
      </.button_dropdown>
  """
  attr :text, :string, default: nil
  attr :text_class, :string, default: nil, doc: "classes for the trigger text, such as truncation for long values"
  attr :leading_icon, :string, default: nil, doc: "an icon before the trigger text"
  attr :short_text, :string, default: nil, doc: "a shorter label shown instead of the text when narrow"
  attr :short_class, :string, default: "lg:hidden", doc: "when the short label shows"
  attr :long_class, :string, default: "max-lg:hidden", doc: "when the full label hides for the short one"
  attr :icon_name, :string, default: nil
  attr :aria_label, :string, default: nil
  attr :class, :string, default: ""
  attr :variant, :string, default: "primary"
  attr :size, :string, default: "default"
  attr :disabled, :boolean, default: false

  attr :tooltip, :string, default: nil, doc: "a styled tooltip for the trigger, used instead of the browser title"
  attr :tooltip_position, :string, default: "bottom"
  attr :tooltip_class, :string, default: "text-nowrap"

  attr :align, :string,
    default: "end",
    values: ["end", "start"],
    doc: "end lines the menu up with the trigger's right edge; start opens it below the left edge"

  attr :menu_class, :string, default: nil

  slot :option, required: true
  slot :trigger, doc: "content for a compact chip trigger, such as a value in a table cell, instead of a button"
  attr :chevron_class, :string, default: nil, doc: "classes for a chip trigger's chevron, such as hiding it when narrow"

  def button_dropdown(assigns) do
    size_class = button_size_class(assigns.size)
    variant_class = resolve_button_variant(nil, assigns.variant, assigns.class)

    assigns =
      assigns
      |> assign(:size_class, size_class)
      |> assign(:variant_class, variant_class)

    ~H"""
    <div
      x-data="{ dropdownOpen: false, menuStyle: {} }"
      x-on:keydown.escape.prevent.stop="dropdownOpen = false; $refs.trigger.focus()"
      x-on:scroll.window.capture="if (!$refs.menu.contains($event.target)) dropdownOpen = false"
      x-on:resize.window="dropdownOpen = false"
      class={["relative flex", @class]}
    >
      <TextComponents.tooltip :if={@tooltip} tooltip={@tooltip} position={@tooltip_position} tooltip_class={@tooltip_class}>
        <.dropdown_trigger {trigger_assigns(assigns)} />
      </TextComponents.tooltip>
      <.dropdown_trigger :if={!@tooltip} {trigger_assigns(assigns)} title={@aria_label} />
      <%!-- x-cloak keeps every menu hidden until Alpine starts, so a list of rows doesn't flash open on load. --%>
      <div
        x-show="dropdownOpen"
        x-cloak
        x-on:click.outside="dropdownOpen = false"
        x-ref="menu"
        x-bind:style="menuStyle"
        class={[
          "theme-dropdown-menu fixed z-40 min-w-40 w-max max-w-[min(18rem,calc(100%-2rem))] rounded-m3-sm border border-theme-outline/80 py-2 text-theme-on-surface shadow-m3-2",
          @menu_class
        ]}
      >
        <ul class="flex flex-col">
          <li :for={option <- @option} class="theme-dropdown-option">
            {render_slot(option)}
          </li>
        </ul>
      </div>
    </div>
    """
  end

  @doc """
  A two-way layout switch, such as Table and Grid. Clicking either half switches to the other
  layout, and the current one is highlighted.

  With `event`, a click sends that event with the other layout as `view`. With `model`, an Alpine
  property holds the layout instead, for a switch outside a LiveView.

  ## Examples

      <.view_toggle
        label="Media layout"
        selected={@view_mode}
        choices={[{"list", "List", "hero-list-bullet"}, {"grid", "Grid", "hero-squares-2x2"}]}
        event="view_change"
      />
  """
  attr :label, :string, required: true
  attr :selected, :string, required: true
  attr :choices, :list, required: true, doc: "two `{value, label, icon}` tuples"
  attr :event, :string, default: nil
  attr :model, :string, default: nil, doc: "the Alpine property that holds the layout"
  attr :label_class, :string, default: "max-sm:sr-only"
  attr :disabled, :boolean, default: false, doc: "greys out the switch where the page has only one layout"
  attr :rest, :global

  def view_toggle(assigns) do
    [{first, _, _}, {second, _, _}] = assigns.choices

    assigns =
      assign(assigns, first: first, second: second, next: if(assigns.selected == first, do: second, else: first))

    ~H"""
    <div class="theme-view-toggle" role="group" aria-label={@label} {@rest}>
      <button
        :for={{value, label, icon} <- @choices}
        type="button"
        disabled={@disabled}
        aria-pressed={to_string(value == @selected)}
        x-bind:aria-pressed={@model && "String(#{@model} === '#{value}')"}
        x-on:click={@model && "#{@model} = #{@model} === '#{@first}' ? '#{@second}' : '#{@first}'"}
        phx-click={@event}
        phx-value-view={@event && @next}
        data-view-toggle={value}
        data-next={@next}
      >
        <CoreComponents.icon name={icon} class="h-4 w-4" aria-hidden="true" />
        <span class={@label_class}>{label}</span>
      </button>
    </div>
    """
  end

  @doc """
  Render a button with an icon. Optionally include a tooltip.

  ## Examples

      <.icon_button icon_name="hero-check" tooltip="Complete" />
  """
  attr :icon_name, :string, required: true
  attr :class, :string, default: ""
  attr :tooltip, :string, default: nil
  attr :tooltip_position, :string, default: "bottom"
  attr :icon_class, :string, default: nil
  attr :variant, :string, default: "outline", values: ["outline", "primary", "warning", "danger", "danger-solid"]
  attr :size, :string, default: "default", values: ["default", "compact", "large"]
  attr :type, :string, default: "button"
  attr :disabled, :boolean, default: false
  attr :href, :any, default: nil
  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil
  attr :method, :string, default: nil
  attr :rest, :global

  def icon_button(assigns) do
    size_class = icon_button_size_class(assigns.size)
    {variant_class, default_icon_class} = icon_button_variant(assigns.variant, assigns.class)
    icon_class = assigns.icon_class || default_icon_class

    assigns =
      assigns
      |> assign(:size_class, size_class)
      |> assign(:variant_class, variant_class)
      |> assign(:resolved_icon_class, icon_class)

    ~H"""
    <TextComponents.tooltip position={@tooltip_position} tooltip={@tooltip} tooltip_class="text-nowrap">
      <%= if (@href || @navigate || @patch) && !@disabled do %>
        <.link
          href={@href}
          navigate={@navigate}
          patch={@patch}
          method={@method}
          class={[
            "theme-icon-button",
            @size_class,
            @variant_class,
            @class
          ]}
          {@rest}
        >
          <CoreComponents.icon name={@icon_name} class={@resolved_icon_class} /> <span class="sr-only">{@tooltip}</span>
        </.link>
      <% else %>
        <button
          class={[
            "theme-icon-button",
            @size_class,
            @variant_class,
            @class
          ]}
          type={@type}
          disabled={@disabled}
          {@rest}
        >
          <CoreComponents.icon name={@icon_name} class={@resolved_icon_class} /> <span class="sr-only">{@tooltip}</span>
        </button>
      <% end %>
    </TextComponents.tooltip>
    """
  end

  defp compact_gap("theme-button-compact"), do: "gap-1.5"
  defp compact_gap(_size_class), do: "gap-2.5"

  defp button_size_class("compact"), do: "theme-button-compact"
  defp button_size_class("large"), do: "theme-button-large"
  defp button_size_class(_), do: ""

  defp icon_button_size_class("compact"), do: "theme-icon-button-compact"
  defp icon_button_size_class("large"), do: "h-11 w-11 min-h-11 min-w-11"
  defp icon_button_size_class(_), do: ""

  defp resolve_button_variant(color, _variant, _class) when is_binary(color) and color != "" do
    color
  end

  defp resolve_button_variant(_color, "outline", _class), do: "theme-outline-button"
  defp resolve_button_variant(_color, "secondary", _class), do: "theme-button-secondary"
  defp resolve_button_variant(_color, "danger", _class), do: "theme-danger-button"
  defp resolve_button_variant(_color, "danger-solid", _class), do: "theme-danger-button-solid"
  defp resolve_button_variant(_color, "warning", _class), do: "theme-warning-button"
  defp resolve_button_variant(_color, "success", _class), do: "theme-success-button"
  defp resolve_button_variant(_color, _variant, _class), do: "theme-primary-button hover:brightness-110"

  defp icon_button_variant("outline", _class), do: {"theme-outline-button", "h-5 w-5 text-theme-on-surface-muted"}
  defp icon_button_variant("primary", _class), do: {"theme-primary-button", "h-5 w-5 text-theme-on-primary"}
  defp icon_button_variant("warning", _class), do: {"theme-warning-button", "h-5 w-5 text-theme-bg"}
  defp icon_button_variant("danger", _class), do: {"theme-danger-button", "h-5 w-5 text-theme-error"}
  defp icon_button_variant("danger-solid", _class), do: {"theme-danger-button-solid", "h-5 w-5 text-theme-on-error"}

  defp icon_button_variant(_variant, class) when is_binary(class) do
    cond do
      String.contains?(class, "theme-primary-button") -> {"", "h-5 w-5 text-theme-on-primary"}
      String.contains?(class, "theme-warning-button") -> {"", "h-5 w-5 text-theme-bg"}
      String.contains?(class, "theme-danger-button-solid") -> {"", "h-5 w-5 text-theme-on-error"}
      String.contains?(class, "theme-danger-button") -> {"", "h-5 w-5 text-theme-error"}
      true -> {"theme-outline-button", "h-5 w-5 text-theme-on-surface-muted"}
    end
  end

  defp trigger_assigns(assigns) do
    Map.take(assigns, [
      :text,
      :text_class,
      :leading_icon,
      :short_text,
      :short_class,
      :long_class,
      :icon_name,
      :aria_label,
      :size_class,
      :variant_class,
      :disabled,
      :align,
      :trigger,
      :chevron_class
    ])
  end

  attr :text, :string, default: nil
  attr :text_class, :string, default: nil
  attr :leading_icon, :string, default: nil
  attr :short_text, :string, default: nil
  attr :short_class, :string, default: nil
  attr :long_class, :string, default: nil
  attr :icon_name, :string, default: nil
  attr :aria_label, :string, default: nil
  attr :title, :string, default: nil
  attr :size_class, :string, default: ""
  attr :variant_class, :string, default: nil
  attr :disabled, :boolean, default: false
  attr :align, :string, default: "end"
  attr :trigger, :list, default: []
  attr :chevron_class, :string, default: nil

  defp dropdown_trigger(assigns) do
    ~H"""
    <button
      x-ref="trigger"
      type="button"
      x-bind:aria-expanded="dropdownOpen"
      x-on:click.prevent="
        const rect = $refs.trigger.getBoundingClientRect();
        const top = Math.max(8, (document.querySelector('header')?.getBoundingClientRect().bottom || 0) + 8);
        const above = Math.max(0, rect.top - top - 8);
        const below = Math.max(0, window.innerHeight - rect.bottom - 16);
        const start = $refs.trigger.dataset.align === 'start';
        const openUpwards = start ? below < 160 && above > below : above > below;
        const side = start
          ? { left: rect.left + 'px' }
          : { right: (document.documentElement.clientWidth - rect.right) + 'px' };
        menuStyle = openUpwards
          ? { bottom: (window.innerHeight - rect.top + 8) + 'px', ...side, maxHeight: Math.min(480, above) + 'px' }
          : { top: (rect.bottom + 8) + 'px', ...side, maxHeight: Math.min(480, below) + 'px' };
        dropdownOpen = !dropdownOpen;
        const opened = menuStyle;
        const fitMenu = () => {
          if (!dropdownOpen || menuStyle !== opened) return;
          const menu = $refs.menu.getBoundingClientRect();
          // Alpine defers showing menus with a click-outside handler.
          if (menu.width === 0) {
            requestAnimationFrame(fitMenu);
            return;
          }
          const width = document.documentElement.clientWidth;
          const { left, right, ...rest } = menuStyle;
          if (menu.left < 16) menuStyle = { ...rest, left: '16px' };
          else if (menu.right > width - 16) menuStyle = { ...rest, right: '16px' };
        };
        if (dropdownOpen) requestAnimationFrame(fitMenu);
      "
      class={
        cond do
          @trigger != [] -> "theme-chip-trigger"
          @icon_name -> ["theme-icon-button", @variant_class]
          true -> ["theme-button", compact_gap(@size_class), @size_class, @variant_class]
        end
      }
      aria-label={@aria_label}
      title={@title}
      disabled={@disabled}
      data-align={@align}
    >
      <%= cond do %>
        <% @trigger != [] -> %>
          {render_slot(@trigger)}
          <CoreComponents.icon
            name="hero-chevron-down"
            class={"h-3.5 w-3.5 shrink-0 opacity-70 transition-transform #{@chevron_class}"}
            x-bind:class="dropdownOpen && 'rotate-180'"
          />
        <% @icon_name -> %>
          <CoreComponents.icon name={@icon_name} class="h-5 w-5" /> <span class="sr-only">{@text || @aria_label}</span>
        <% true -> %>
          <CoreComponents.icon :if={@leading_icon} name={@leading_icon} class="-mr-1 h-4 w-4" />
          <span :if={@short_text} class={@short_class}>{@short_text}</span>
          <span :if={@text_class} class={[@text_class, @short_text && @long_class]}>{@text}</span>
          <span :if={is_nil(@text_class) && @short_text} class={@long_class}>{@text}</span> {if is_nil(@text_class) &&
                                                                                                  is_nil(@short_text),
                                                                                                do: @text}
          <CoreComponents.icon
            name="hero-chevron-down"
            class="-mr-1 h-3.5 w-3.5 fill-current duration-200 ease-linear"
            x-bind:class="dropdownOpen && 'rotate-180'"
          />
      <% end %>
    </button>
    """
  end
end
