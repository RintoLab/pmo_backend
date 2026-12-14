defmodule RintoPMOWeb.PrototypePreview.SettingsTest do
  use ExUnit.Case, async: true

  alias RintoPMOWeb.PrototypePreview.Settings

  @config [
    origin: "https://preview.test",
    frame_origin: "https://app.pmo.test",
    api_host: "api.pmo.test",
    port: 4101
  ]

  test "binds to IPv4 loopback by default and for blank values" do
    assert Settings.bind_ip!(Settings.build!(@config)) == {127, 0, 0, 1}

    for value <- [nil, "", " \t\n"] do
      settings = Settings.build!(Keyword.put(@config, :bind_ip, value))
      assert Settings.bind_ip!(settings) == {127, 0, 0, 1}
    end
  end

  test "accepts trimmed IPv4 and IPv6 literals" do
    for {value, expected} <- [
          {"0.0.0.0", {0, 0, 0, 0}},
          {" 192.0.2.10 ", {192, 0, 2, 10}},
          {"\t2001:db8::1 ", {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}}
        ] do
      settings = Settings.build!(Keyword.put(@config, :bind_ip, value))
      assert Settings.bind_ip!(settings) == expected
    end
  end

  test "rejects invalid bind addresses without disclosing the configured value" do
    for value <- [
          "localhost",
          "https://user:secret@preview.test",
          "127.0.0.1:4101",
          "[::1]",
          "127.1",
          "0177.0.0.1",
          "256.0.0.1",
          "fe80::1%eth0",
          "fe80::1%1",
          {127, 0, 0, 1},
          false
        ] do
      assert_raise RuntimeError,
                   "RINTO_PROTOTYPE_PREVIEW_BIND_IP must be a valid IP address",
                   fn ->
                     Settings.build!(Keyword.put(@config, :bind_ip, value))
                   end
    end
  end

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

  test "only the opted-in development instance can use paired hosts under the dev wildcard" do
    paired = [
      origin: "https://sample-preview.dev.kenton.wang",
      frame_origin: "https://sample.dev.kenton.wang",
      api_host: "sample.dev.kenton.wang",
      port: 4101
    ]

    assert_raise RuntimeError, ~r/must not share a cookie domain/, fn ->
      Settings.build!(paired)
    end

    dev = Keyword.put(paired, :dev_instance, "sample")

    assert %Settings{dev_instance: "sample", host: "sample-preview.dev.kenton.wang"} =
             Settings.build!(dev)

    assert_raise RuntimeError, ~r/RINTO_PROTOTYPE_PREVIEW_BIND_IP/, fn ->
      Settings.build!(Keyword.put(dev, :bind_ip, "not-an-ip"))
    end

    for invalid <- [
          [origin: "https://sample.dev.kenton.wang"],
          [origin: "https://another-preview.dev.kenton.wang"],
          [origin: "https://sample-preview.dev.kenton.wang:9443"],
          [frame_origin: "https://other.dev.kenton.wang"],
          [api_host: "sample-preview.dev.kenton.wang"],
          [api_host: "api.kenton.wang"]
        ] do
      assert_raise RuntimeError, ~r/needs the HTTPS frame and preview hosts/, fn ->
        Settings.build!(Keyword.merge(dev, invalid))
      end
    end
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
