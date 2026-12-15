defmodule Pinchflat.RetentionRuntimeConfigTest do
  @moduledoc false

  use ExUnit.Case, async: false

  alias Pinchflat.Diagnostics.DatabaseMaintenanceWorker
  alias Pinchflat.Discovery
  alias Pinchflat.Downloading.{MediaQualityUpgradeWorker, MediaRetentionWorker}

  @maintenance_schedules [
    {"QUALITY_UPGRADE_CRON", MediaQualityUpgradeWorker, "0 2 * * *", "10 12 * * *"},
    {"DISCOVERY_CRON", Discovery.Worker, "0 3 * * *", "20 13 * * *"},
    {"DB_COMPACTION_CRON", DatabaseMaintenanceWorker, "0 3 1 * *", "30 14 1 * *"}
  ]
  @env_vars ~w(RETENTION_CRON RETENTION_TIMEZONE TZ) ++ Enum.map(@maintenance_schedules, &elem(&1, 0))

  setup do
    previous_values = Map.new(@env_vars, &{&1, System.get_env(&1)})
    Enum.each(@env_vars, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(previous_values, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    :ok
  end

  test "defaults to daily retention at 01:00 UTC" do
    assert retention_entry() == {"0 1 * * *", MediaRetentionWorker, timezone: "Etc/UTC"}
    assert :ok = Oban.Cron.validate(cron_config())
  end

  test "uses the configured cron and retention timezone only for retention" do
    original_entries = other_entries()

    System.put_env("RETENTION_CRON", "0 */4 * * *")
    System.put_env("RETENTION_TIMEZONE", "Europe/Berlin")
    System.put_env("TZ", "America/New_York")

    assert retention_entry() == {"0 */4 * * *", MediaRetentionWorker, timezone: "Europe/Berlin"}
    assert other_entries() == original_entries
    assert :ok = Oban.Cron.validate(cron_config())
  end

  test "keeps the default UTC schedule when only TZ is configured" do
    System.put_env("TZ", "Europe/Berlin")

    assert retention_entry() == {"0 1 * * *", MediaRetentionWorker, timezone: "Etc/UTC"}
  end

  test "uses the retention timezone with the default schedule" do
    System.put_env("RETENTION_TIMEZONE", "Europe/Berlin")

    assert retention_entry() == {"0 1 * * *", MediaRetentionWorker, timezone: "Europe/Berlin"}
  end

  test "uses UTC with a custom schedule regardless of TZ" do
    System.put_env("RETENTION_CRON", "0 */4 * * *")
    System.put_env("TZ", "Europe/Berlin")

    assert retention_entry() == {"0 */4 * * *", MediaRetentionWorker, timezone: "Etc/UTC"}
  end

  test "rejects invalid and empty cron expressions" do
    for value <- ["", "not a cron", "60 * * * *"] do
      System.put_env("RETENTION_CRON", value)
      assert {:error, _reason} = Oban.Cron.validate(cron_config())
    end
  end

  test "rejects invalid and empty timezones" do
    for value <- ["", "Invalid/Timezone"] do
      System.put_env("RETENTION_TIMEZONE", value)
      assert {:error, _reason} = Oban.Cron.validate(cron_config())
    end
  end

  test "keeps the maintenance defaults and accepts custom UTC schedules" do
    assert_maintenance_schedules(2)
    System.put_env("TZ", "Europe/Berlin")

    for {name, _worker, _default, custom} <- @maintenance_schedules do
      System.put_env(name, custom)
    end

    assert_maintenance_schedules(3)
    assert retention_entry() == {"0 1 * * *", MediaRetentionWorker, timezone: "Etc/UTC"}
    assert :ok = Oban.Cron.validate(cron_config())
  end

  test "rejects invalid and empty custom maintenance schedules for active workers" do
    for {name, worker, _default, _custom} <- @maintenance_schedules,
        maintenance_enabled?(worker),
        value <- ["", "60 * * * *"] do
      System.put_env(name, value)
      assert {:error, _reason} = Oban.Cron.validate(cron_config())
      System.delete_env(name)
    end
  end

  defp assert_maintenance_schedules(expression_position) do
    crontab = Keyword.fetch!(cron_config(), :crontab)

    for schedule <- @maintenance_schedules do
      worker = elem(schedule, 1)
      entry = Enum.find(crontab, &(elem(&1, 1) == worker))

      if maintenance_enabled?(worker) do
        assert entry == {elem(schedule, expression_position), worker}
      else
        assert is_nil(entry)
      end
    end
  end

  defp maintenance_enabled?(DatabaseMaintenanceWorker),
    do: Application.get_env(:pinchflat, :database_adapter) == :sqlite

  defp maintenance_enabled?(_worker), do: true

  defp retention_entry do
    cron_config()
    |> Keyword.fetch!(:crontab)
    |> Enum.find(&(elem(&1, 1) == MediaRetentionWorker))
  end

  defp other_entries do
    cron_config()
    |> Keyword.fetch!(:crontab)
    |> Enum.reject(&(elem(&1, 1) == MediaRetentionWorker))
    |> Enum.map(fn
      {_boot_time_cron, Pinchflat.YtDlp.UpdateWorker} -> {:boot_time_cron, Pinchflat.YtDlp.UpdateWorker}
      entry -> entry
    end)
  end

  defp cron_config do
    "config/runtime.exs"
    |> Config.Reader.read!(env: :test)
    |> get_in([:pinchflat, Oban, :plugins])
    |> Keyword.fetch!(Oban.Plugins.Cron)
  end
end
