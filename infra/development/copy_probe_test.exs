Code.require_file("copy_probe.exs", __DIR__)
ExUnit.start()
{:ok, _} = Application.ensure_all_started(:ex_oss)

defmodule CopyProbeTest do
  use ExUnit.Case, async: false

  @env %{
    "ATTACHMENT_TEST_S3_ENDPOINT" => "http://minio:9000",
    "ATTACHMENT_TEST_S3_BUCKET" => "isolated",
    "ATTACHMENT_TEST_S3_ACCESS_KEY" => "example",
    "ATTACHMENT_TEST_S3_SECRET_KEY" => "fixture",
    "ATTACHMENT_TEST_S3_REGION" => "us-east-1",
    "APPROVED_DISPOSABLE_BUCKET" => "isolated",
    "SANDBOX_WORK_BUCKET" => "work"
  }

  test "refuses ambiguous, live, or unapproved targets before I/O" do
    for {name, value} <- [
          {"SANDBOX_WORK_BUCKET", "isolated"},
          {"APPROVED_DISPOSABLE_BUCKET", "other"},
          {"ATTACHMENT_TEST_S3_ENDPOINT", "https://other.test"},
          {"MINIO_ROOT_USER", "unexpected"}
        ] do
      assert_raise MatchError, fn -> CopyProbe.target!(Map.put(@env, name, value)) end
    end
  end

  test "runs the signed operations and observes conditional responses" do
    assert :ok = CopyProbe.verify(CopyProbe.target!(@env), __MODULE__)
  end

  test "detects silent overwrite even if the store says 412" do
    Process.put(:overwrite, true)
    assert_raise MatchError, fn -> CopyProbe.verify(CopyProbe.target!(@env), __MODULE__) end
  end

  # In-memory wire fixture; no socket, no actual signature or MinIO validation.
  def run(req) do
    "minio" = req.url.host
    "/isolated/" <> _ = path = req.url.path
    header = fn name -> List.first(Req.Request.get_header(req, name)) end
    old = Process.get(path)

    res =
      case {req.method, header.("x-amz-copy-source")} do
        {:put, nil} ->
          "*" = header.("if-none-match")
          true = String.contains?(req.url.query, "X-Amz-Signature")

          cond do
            old -> Req.Response.new(status: 412)
            header.("content-type") == "text/plain" -> Req.Response.new(status: 403)
            true -> save(path, req.body, header)
          end

        {:put, src} ->
          "*" = header.("if-none-match")
          "REPLACE" = header.("x-amz-metadata-directive")
          source = Process.get("/" <> String.trim_leading(URI.decode(src), "/"))

          cond do
            old ->
              if Process.get(:overwrite), do: save(path, source.body, header)
              Req.Response.new(status: 412)

            header.("x-amz-copy-source-if-match") != ~s("etag") ->
              Req.Response.new(status: 412)

            true ->
              save(path, source.body, header)
          end

        {:get, nil} ->
          case header.("range") do
            nil ->
              old || Req.Response.new(status: 404)

            "bytes=0-0" ->
              %{old | status: 206, body: binary_part(old.body, 0, 1)}
              |> Req.Response.put_header("content-range", "bytes 0-0/#{byte_size(old.body)}")
          end
      end

    {req, res}
  end

  defp save(path, bytes, header) do
    headers =
      for name <- ["content-type", "x-amz-meta-rinto-source-etag"],
          value = header.(name),
          do: {name, value}

    stored = Req.Response.new(status: 200, headers: [{"etag", ~s("etag")} | headers], body: bytes)
    Process.put(path, stored)
    %{stored | body: ""}
  end
end
