defmodule RintoPMOWeb.PrototypePreview.SettingsTest do
  use ExUnit.Case, async: true

  alias RintoPMOWeb.PrototypePreview.Settings

  @config [
    origin: "https://preview.test",
    frame_origin: "https://app.pmo.test",
    api_host: "api.pmo.test",
    port: 4101
  ]

  test "accepts a distinct HTTPS site or the documented pair of local hosts" do
    assert %Settings{origin: "https://preview.test", frame_origin: "https://app.pmo.test"} =
             Settings.build!(@config)

    local =
      Keyword.merge(@config,
        origin: "http://127.0.0.1:4101/",
        frame_origin: "http://localhost:5173",
        api_host: "localhost"
      )

    assert %Settings{origin: "http://127.0.0.1:4101", host: "127.0.0.1"} =
             Settings.build!(local)
  end

  test "wrong schemes or paths and PMO cookie domains cannot enable the listener" do
    for origin <- ["http://preview.test", "https://preview.test/path", "https://preview.test?q=1"] do
      assert_raise RuntimeError, ~r/RINTO_PROTOTYPE_PREVIEW_ORIGIN/, fn ->
        Settings.build!(Keyword.put(@config, :origin, origin))
      end
    end

    for invalid <- [
          [origin: "https://preview.pmo.test"],
          [frame_origin: "https://app.preview.test"],
          [api_host: "api.preview.test."]
        ] do
      assert_raise RuntimeError, ~r/must not share a cookie domain/, fn ->
        Settings.build!(Keyword.merge(@config, invalid))
      end
    end
  end
end
