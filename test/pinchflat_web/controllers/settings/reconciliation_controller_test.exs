defmodule PinchflatWeb.Settings.ReconciliationControllerTest do
  use PinchflatWeb.ConnCase

  import Phoenix.LiveViewTest
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Repo
  alias Pinchflat.Reconciliation
  alias Pinchflat.Reconciliation.ReconcilePlan
  alias Pinchflat.Reconciliation.ReconcileWorker

  describe "show" do
    test "renders the page", %{conn: conn} do
      conn = get(conn, ~p"/reconciliation")

      assert html_response(conn, 200) =~ "Scan and Build Plan"
    end

    test "renders with an existing plan and a preselected source", %{conn: conn} do
      source = source_fixture()
      {:ok, _plan} = Reconciliation.create_plan(%{mode: :local, source_id: source.id, status: :ready})

      conn = get(conn, ~p"/reconciliation?source_id=#{source.id}")

      assert html_response(conn, 200) =~ "Past Runs"
    end
  end

  describe "build" do
    test "starts a dry run and redirects", %{conn: conn} do
      conn = post(conn, ~p"/reconciliation", plan: %{mode: "local", source_id: "all"})

      assert redirected_to(conn) == ~p"/reconciliation"
      assert conn.assigns[:flash]["info"] =~ "Scan started"
      assert [%ReconcilePlan{source_id: nil, mode: :local}] = Repo.all(ReconcilePlan)
    end

    test "scopes the run to a source when given", %{conn: conn} do
      source = source_fixture()

      post(conn, ~p"/reconciliation", plan: %{mode: "full", source_id: to_string(source.id)})

      assert [%ReconcilePlan{mode: :full, source_id: source_id}] = Repo.all(ReconcilePlan)
      assert source_id == source.id
    end

    test "shows an error when a run is already queued", %{conn: conn} do
      {:ok, _} = ReconcileWorker.kickoff_build(:local)

      conn = post(conn, ~p"/reconciliation", plan: %{mode: "local", source_id: "all"})

      assert conn.assigns[:flash]["error"] =~ "already queued or running"
    end
  end

  describe "apply" do
    test "kicks off the apply job for a ready plan", %{conn: conn} do
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :ready})

      conn = post(conn, ~p"/reconciliation/apply/#{plan.id}")

      assert redirected_to(conn) == ~p"/reconciliation"
      assert conn.assigns[:flash]["info"] =~ "Applying the plan"
    end

    test "shows an error for a stale plan", %{conn: conn} do
      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :stale})

      conn = post(conn, ~p"/reconciliation/apply/#{plan.id}")

      assert conn.assigns[:flash]["error"] =~ "no longer be applied"
    end
  end

  describe "ReconcilePlanLive" do
    test "keeps refreshing via tick while a plan is building", %{conn: conn} do
      original_interval = Application.get_env(:pinchflat, :reconcile_poll_interval_ms)
      Application.put_env(:pinchflat, :reconcile_poll_interval_ms, 20)

      on_exit(fn ->
        if original_interval do
          Application.put_env(:pinchflat, :reconcile_poll_interval_ms, original_interval)
        else
          Application.delete_env(:pinchflat, :reconcile_poll_interval_ms)
        end
      end)

      {:ok, plan} = Reconciliation.create_plan(%{mode: :local, status: :building})
      {:ok, view, html} = live_isolated(conn, Pinchflat.Settings.ReconcilePlanLive)

      assert html =~ "Scan in progress"

      {:ok, _} = Reconciliation.update_plan(plan, %{status: :ready, move_count: 2})

      Process.sleep(100)
      refreshed = render(view)

      assert refreshed =~ "Ready to review"
      assert refreshed =~ "Apply This Plan"
    end

    test "shows a wait-timeout message while ready and clears it when apply starts", %{conn: conn} do
      timeout_message =
        "Apply waited 30 minutes for TestJobWorker to finish and stopped before moving any files. Apply again when they are done."

      {:ok, plan} =
        Reconciliation.create_plan(%{
          mode: :local,
          status: :ready,
          move_count: 1,
          error_message: timeout_message
        })

      {:ok, view, html} = live_isolated(conn, Pinchflat.Settings.ReconcilePlanLive)

      assert html =~ timeout_message
      assert html =~ "Apply This Plan"

      {:ok, _} = Reconciliation.update_plan(plan, %{status: :applying, error_message: nil})
      send(view.pid, :tick)
      applying_html = render(view)

      refute applying_html =~ timeout_message
      assert applying_html =~ "Applying"
    end
  end
end
