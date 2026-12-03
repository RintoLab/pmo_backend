defmodule RintoPMOWeb.MCP.ScheduleToolsTest do
  use RintoPMOWeb.MCPHelpers, async: true

  import RintoPMOWeb.MCPHelpers

  alias RintoPMO.Calendar
  alias RintoPMOWeb.MCP.Toolsets

  @server Toolsets.server(:pm)

  describe "schedule" do
    test "answers this week when asked nothing" do
      this_week = Date.to_iso8601(Calendar.current_week())

      assert {:ok, %{weeks: [week]}} = call(@server, "schedule", %{})
      assert week["week"] == this_week
      assert week["overflow"] == []
      assert week["blocked"] == []
    end

    test "refuses a window longer than a year" do
      assert refusal!(call(@server, "schedule", %{"from" => "2020-01-01", "to" => "2026-01-01"})) =~
               "must be at most 52 weeks after from"
    end
  end

  describe "history" do
    test "renders what was worked in the window" do
      task = insert(:task, started_at: DateTime.utc_now())

      assert {:ok, %{records: [record]}} = call(@server, "history", %{})
      assert record["task"]["id"] == task.id
      assert record["started_on"] == Date.to_iso8601(Date.utc_today())
      assert Map.has_key?(record, "expected_minutes")
    end
  end

  describe "calibration" do
    test "answers both groupings" do
      assert {:ok, %{weeks: weeks, difficulty: difficulty}} =
               call(@server, "calibration", %{"from" => "2026-06-08", "to" => "2026-06-14"})

      assert [%{"week" => "2026-06-08"}] = weeks
      assert length(difficulty) == 7
      assert Enum.all?(difficulty, &Map.has_key?(&1, "median_actual_minutes"))
    end

    test "refuses a window that runs backwards" do
      assert refusal!(
               call(@server, "calibration", %{"from" => "2026-06-14", "to" => "2026-06-08"})
             ) =~ "must not be after to"
    end
  end
end
