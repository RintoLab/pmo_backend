defmodule RintoPMOWeb.V1.WorksetPrototypeControllerTest do
  use RintoPMOWeb.ConnCase, async: false

  alias RintoPMO.Reviews
  alias RintoPMOWeb.PrototypePreview.{Listener, Settings}

  @settings [
    origin: "https://prototype.example/",
    frame_origin: "https://pmo.example.com",
    api_host: "api.example.com",
    port: 4101
  ]

  setup do
    previous = Application.get_env(:rinto_pmo_web, Settings)
    Application.put_env(:rinto_pmo_web, Settings, @settings)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:rinto_pmo_web, Settings, previous),
        else: Application.delete_env(:rinto_pmo_web, Settings)
    end)

    {:ok, workset} = Reviews.create_review(%{"title" => "Design review"})
    %{workset: workset, base: "/api/v1/worksets/#{workset.id}/prototypes"}
  end

  test "persists original files across submissions and grants a scoped isolated preview", %{
    conn: conn,
    workset: workset,
    base: base
  } do
    entry =
      ~s(<link rel="stylesheet" href="../assets/site.css"><script type="module" src="../assets/site.mjs"></script><a href="detail/">Details</a><img src="../assets/pixel.png">)

    png = <<0x89, 0x50, 0x4E, 0x47, 0, 255>>

    prototype =
      create!(conn, base, "Shop", "pages/home 页.html", [
        file("pages/home 页.html", entry),
        file("assets/site.css", "body{color:blue}"),
        file("assets/pixel.png", png)
      ])

    assert %{"id" => id, "file_count" => 3, "ready" => true} = prototype

    append =
      submit(conn, base <> "/#{id}/files", %{
        files: [
          file("pages/detail/index.html", "<p>Details</p>"),
          file("assets/site.mjs", "export {};")
        ]
      })

    assert %{"data" => %{"file_count" => 5, "workset_id" => workset_id}} =
             json_response(append, 200)

    assert workset_id == workset.id

    isolated =
      create!(conn, base, "Different", "other.html", [file("other.html", "<p>Other</p>")])

    assert %{"data" => [%{"id" => ^id}, second]} = json_response(get(conn, base), 200)
    assert second == isolated

    %{url: url, prefix: prefix} = grant!(conn, base, id)
    assert url == prefix <> "pages/home%20%E9%A1%B5.html"
    html = preview(url)
    assert html.status == 200
    assert html.resp_body == entry
    assert get_resp_header(html, "content-type") == ["text/html"]
    assert get_resp_header(html, "cache-control") == ["no-store"]
    assert get_resp_header(html, "referrer-policy") == ["no-referrer"]
    assert get_resp_header(html, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(html, "set-cookie") == []
    assert get_resp_header(html, "access-control-allow-origin") == ["null"]
    assert [policy] = get_resp_header(html, "content-security-policy")
    assert "sandbox allow-scripts" in String.split(policy, "; ")
    assert "frame-ancestors https://pmo.example.com" in String.split(policy, "; ")
    assert "script-src 'unsafe-inline' #{prefix}" in String.split(policy, "; ")
    assert "connect-src #{prefix}" in String.split(policy, "; ")

    assert preview(prefix <> "pages/detail/").resp_body == "<p>Details</p>"
    assert preview(prefix <> "assets/site.css?v=2").resp_body == "body{color:blue}"
    assert preview(prefix <> "assets/pixel.png").resp_body == png
    js = preview(prefix <> "assets/site.mjs")
    assert js.resp_body == "export {};"
    assert get_resp_header(js, "content-type") == ["text/javascript"]
    assert preview(prefix <> "other.html").status == 404
  end

  test "requires the actor token, exact workset and an unexpired scoped grant", %{
    conn: conn,
    base: base
  } do
    %{"id" => id} = create!(conn, base, "Shop", "index.html", [file("index.html", "<p>Shop</p>")])
    assert json_response(get(build_conn(), base), 401)
    assert json_response(submit(build_conn(), base, %{title: "No"}), 401)
    assert json_response(submit(build_conn(), base <> "/#{id}/preview", %{}), 401)

    {:ok, other} = Reviews.create_review(%{"title" => "Other workset"})
    other_path = "/api/v1/worksets/#{other.id}/prototypes/#{id}"

    assert_error_sent 404, fn -> submit(conn, other_path <> "/preview", %{}) end

    assert_error_sent 404, fn ->
      submit(conn, other_path <> "/files", %{files: [file("another.html", "")]})
    end

    %{url: url, prefix: prefix} = grant!(conn, base, id)

    expired =
      Phoenix.Token.sign(@endpoint, "workset-prototype-preview-v1", id,
        signed_at: System.system_time(:second) - 901
      )

    assert preview("https://prototype.example/p/#{expired}/index.html").status == 404
    assert preview("https://prototype.example/p/not-a-grant/index.html").status == 404
    assert preview(String.replace(url, "/p/", "/api/v1/worksets/")).status == 404
    assert preview(String.replace(url, "prototype.example", "pmo.example.com")).status == 404
    assert preview(url, method: "POST").status == 404
    assert preview(url, header: {"cookie", "session=present"}).status == 404
    assert preview(url, header: {"authorization", "Bearer unwanted"}).status == 404
    assert preview(prefix <> "x%2findex.html").status == 404
    assert preview(prefix <> "%2e/index.html").status == 404
    assert preview(prefix <> "%252e/index.html").status == 404
    assert preview(prefix <> "%00index.html").status == 404
    assert preview(prefix <> "/index.html").status == 404
    assert get(conn, URI.parse(url).path).status == 404

    unusable_host = %{conn | host: "prototype.example"}

    assert %{"error" => "prototype_preview_unavailable"} =
             json_response(submit(unusable_host, base <> "/#{id}/preview", %{}), 503)

    Application.delete_env(:rinto_pmo_web, Settings)

    assert %{"error" => "prototype_preview_unavailable"} =
             json_response(submit(conn, base <> "/#{id}/preview", %{}), 503)
  end

  test "drafts become ready only when their declared entry is uploaded; archives forbid edits", %{
    conn: conn,
    workset: workset,
    base: base
  } do
    assert %{"id" => id, "ready" => false} =
             create!(conn, base, "Draft", "site/index.html", [file("site/style.css", "")])

    assert %{"error" => "prototype_not_ready"} =
             json_response(submit(conn, base <> "/#{id}/preview", %{}), 409)

    assert %{"data" => %{"ready" => true}} =
             json_response(
               submit(conn, base <> "/#{id}/files", %{files: [file("site/index.html", "ok")]}),
               200
             )

    assert {:ok, _} = Reviews.set_archived(workset.id, true)

    assert %{"error" => "review_archived"} =
             json_response(
               submit(conn, base <> "/#{id}/files", %{files: [file("later.html", "")]}),
               409
             )

    assert %{"error" => "review_archived"} =
             json_response(
               submit(conn, base, %{
                 title: "New",
                 entry_path: "index.html",
                 files: [file("index.html", "")]
               }),
               409
             )

    assert %{url: url} = grant!(conn, base, id)
    assert preview(url).resp_body == "ok"
  end

  test "rejects unsafe and duplicate paths, invalid base64 and oversized batches atomically", %{
    conn: conn,
    base: base
  } do
    %{"id" => id} = create!(conn, base, "Shop", "index.html", [file("index.html", "original")])
    path = base <> "/#{id}/files"

    for bad <- [
          "/absolute.js",
          "a/../b.js",
          "a//b.js",
          "a/./b.js",
          "a\\b.js",
          "%2e/x",
          "x?y",
          "x#y",
          "x\0y",
          String.duplicate("a", 513)
        ] do
      assert %{"error" => "invalid_prototype_bundle"} =
               json_response(submit(conn, path, %{files: [file(bad, "")]}), 422)
    end

    assert %{"error" => "invalid_prototype_bundle"} =
             json_response(
               submit(conn, path, %{files: [%{path: "new.js", content_base64: "!"}]}),
               422
             )

    assert %{"error" => "invalid_prototype_bundle"} =
             json_response(
               submit(conn, path, %{files: [file("dup.js", ""), file("dup.js", "")]}),
               422
             )

    for conflict <- ["index.html", "index.html/child.html"] do
      assert %{"error" => "prototype_path_conflict"} =
               json_response(
                 submit(conn, path, %{files: [file("ok.css", ""), file(conflict, "")]}),
                 409
               )
    end

    assert %{"error" => "validation_error"} =
             json_response(
               submit(conn, base, %{
                 title: "Bad",
                 entry_path: "site.js",
                 files: [file("site.js", "")]
               }),
               422
             )

    for oversized <- [
          [file("big.bin", :binary.copy(<<0>>, 2 * 1024 * 1024 + 1))],
          Enum.map(1..200, &file("item#{&1}.png", ""))
        ] do
      assert %{"error" => "prototype_too_large"} =
               json_response(submit(conn, path, %{files: oversized}), 413)
    end

    assert %{"data" => [%{"file_count" => 1}]} = json_response(get(conn, base), 200)
    %{url: url, prefix: prefix} = grant!(conn, base, id)
    assert preview(url).resp_body == "original"
    assert preview(prefix <> "ok.css").status == 404
  end

  test "enforces the total byte budget and stays below the JSON transport limit", %{
    conn: conn,
    base: base
  } do
    large = :binary.copy(<<255>>, 2 * 1024 * 1024)
    medium = binary_part(large, 0, 1024 * 1024)

    %{"id" => id, "byte_size" => bytes} =
      create!(conn, base, "Maximum", "index.html", [
        file("index.html", ""),
        file("a.bin", large),
        file("b.bin", large),
        file("c.bin", medium)
      ])

    assert bytes == 5 * 1024 * 1024

    assert %{"error" => "prototype_too_large"} =
             json_response(
               submit(conn, base <> "/#{id}/files", %{files: [file("extra.bin", <<0>>)]}),
               413
             )
  end

  test "allows 100 prototypes per workset and rejects the next one", %{conn: conn, base: base} do
    for n <- 1..100 do
      assert %{"title" => "Prototype " <> _} =
               create!(conn, base, "Prototype #{n}", "index.html", [file("index.html", "")])
    end

    assert %{"error" => "prototype_too_large"} =
             json_response(
               submit(conn, base, %{
                 title: "One too many",
                 entry_path: "index.html",
                 files: [file("index.html", "")]
               }),
               413
             )

    assert %{"data" => data} = json_response(get(conn, base), 200)
    assert length(data) == 100
  end

  defp file(path, bytes), do: %{path: path, content_base64: Base.encode64(bytes)}

  defp create!(conn, base, title, entry, files) do
    %{"data" => prototype} =
      conn |> submit(base, %{title: title, entry_path: entry, files: files}) |> json_response(201)

    prototype
  end

  defp submit(conn, path, body) do
    conn |> put_req_header("content-type", "application/json") |> post(path, JSON.encode!(body))
  end

  defp grant!(conn, base, id) do
    response = submit(conn, base <> "/#{id}/preview", %{})
    assert %{"data" => %{"url" => url, "expires_in" => 900}} = json_response(response, 200)
    assert get_resp_header(response, "cache-control") == ["no-store"]
    assert ["https:", "", "prototype.example", "p", token | _] = String.split(url, "/")
    %{url: url, prefix: "https://prototype.example/p/#{token}/"}
  end

  defp preview(url, opts \\ []) do
    conn = Plug.Test.conn(Keyword.get(opts, :method, "GET"), url)

    conn =
      case opts[:header] do
        {key, value} -> put_req_header(conn, key, value)
        nil -> conn
      end

    Listener.call(conn, Settings.build!(@settings))
  end
end
