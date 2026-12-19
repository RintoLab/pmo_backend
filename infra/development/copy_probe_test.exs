Code.require_file("copy_probe.exs", __DIR__)
ExUnit.start()

defmodule CopyProbeTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  @env %{
    "ATTACHMENT_TEST_S3_ENDPOINT" => "http://minio:9000",
    "ATTACHMENT_TEST_S3_BUCKET" => "isolated",
    "ATTACHMENT_TEST_S3_ACCESS_KEY" => "fixture-key",
    "ATTACHMENT_TEST_S3_SECRET_KEY" => "fixture-secret",
    "ATTACHMENT_TEST_S3_REGION" => "us-east-1",
    "APPROVED_DISPOSABLE_BUCKET" => "isolated",
    "SANDBOX_WORK_BUCKET" => "work"
  }
  @source ~s("11111111111111111111111111111111")
  @old ~s("22222222222222222222222222222222")
  @marker "x-amz-meta-rinto-source-etag"

  defp probe(mode, expected \\ :error, env \\ @env) do
    Process.put(:mode, mode)
    log = capture_io(fn -> assert CopyProbe.probe(env, __MODULE__) == expected end)

    for secret <-
          ~w(fixture-key fixture-secret X-Amz-Signature Authorization reflected-secret old-object %PDF-probe) do
      refute log =~ secret
    end

    log
  end

  test "refuses ambiguous, live, or unapproved targets before signing or I/O" do
    for {name, value} <- [
          {"SANDBOX_WORK_BUCKET", "isolated"},
          {"APPROVED_DISPOSABLE_BUCKET", "other"},
          {"ATTACHMENT_TEST_S3_ENDPOINT", "https://other.test"},
          {"MINIO_ROOT_USER", "unexpected"}
        ] do
      log = probe(:invalid, :error, Map.put(@env, name, value))
      assert log =~ "step=target phase=local"
      refute log =~ "phase=sign"
      refute log =~ "phase=send"
    end
  end

  test "records the occupied target on both sides of the raw COPY response" do
    log = probe(:normal, :ok)
    [before, after_copy] = String.split(log, "step=occupied_copy phase=response status=412")
    assert before =~ "step=source_put phase=sign"
    assert before =~ "step=occupied_copy create_only=true matches_source_etag=true"
    assert after_copy =~ "step=wrong_source_copy create_only=true matches_source_etag=false"
    assert before =~ "step=occupied_put phase=response status=200"

    assert before =~
             "step=before phase=response status=200 bytes=10 sha256=#{digest("old-object")}"

    assert after_copy =~ "xml_code=PreconditionFailed"

    assert after_copy =~
             "step=after phase=response status=200 bytes=10 sha256=#{digest("old-object")}"

    for part <- [before, after_copy],
        do: assert(part =~ "etag=#{@old} type=application/octet-stream marker=previous")

    assert after_copy =~ "unchanged=true"
    assert after_copy =~ "step=wrong_source_copy phase=response status=412"
    assert after_copy =~ "step=wrong_source_check phase=response status=404"
    assert after_copy =~ "step=fresh_copy phase=response status=200"
    assert after_copy =~ "step=range phase=response status=206"
  end

  test "retains a rejected placeholder PUT without logging reflected credentials" do
    log = probe(:deny_put)
    assert log =~ "step=occupied_put phase=response status=403"
    assert log =~ "request_id=0123456789ABCDEF etag=redacted type=application/xml marker=redacted"
    assert log =~ "xml_code=SignatureDoesNotMatch"
    assert log =~ "step=occupied_put phase=assert"
    refute log =~ "step=occupied_copy"
  end

  test "detects silent overwrite despite 412 and retains both digests" do
    log = probe(:overwrite)
    assert log =~ "step=occupied_copy phase=response status=412"
    assert log =~ "step=before phase=response status=200 bytes=10 sha256=#{digest("old-object")}"
    assert log =~ "step=after phase=response status=200 bytes=10 sha256=#{digest("%PDF-probe")}"
    assert log =~ "etag=#{@source} type=application/octet-stream marker=#{digest(@source)}"
    assert log =~ "unchanged=false"
    refute log =~ "step=wrong_source_copy"
  end

  test "a 2xx overwrite cannot be mistaken for a successful precondition" do
    log = probe(:ignore_condition)
    assert log =~ "step=occupied_copy phase=response status=200"
    assert log =~ "unchanged=false"
    refute log =~ "step=wrong_source_copy"
  end

  test "records an unexpected status before rejecting it, never retries" do
    log = probe(:unavailable)
    assert log =~ "step=occupied_copy phase=response status=503"
    assert log =~ "xml_code=SlowDown"
    assert log =~ "unchanged=true"
    assert Process.get(:copies) == 1
    refute log =~ "step=wrong_source_copy"
  end

  test "a lost response is not resolved by an unchanged target" do
    log = probe(:lost)
    assert log =~ "step=occupied_copy phase=no_response reason=timeout"
    refute log =~ "step=occupied_copy phase=response"
    assert log =~ "unchanged=true"
    assert Process.get(:copies) == 1
    refute log =~ "step=wrong_source_copy"
  end

  test "a failed post-read does not erase the response or print the exception" do
    log = probe(:after_error)
    assert log =~ "step=occupied_copy phase=response status=412"
    assert log =~ "step=after phase=no_response"
    refute log =~ "unchanged=true"
    assert Process.get(:copies) == 1
  end

  # In-memory Finch substitute: exercise the same response observer and
  # retry guard as the real probe, without validating signatures or using sockets.
  def run(req) do
    "minio" = req.url.host
    "/isolated/" <> _ = path = req.url.path
    header = fn name -> List.first(Req.Request.get_header(req, name)) end
    old = Process.get(path)
    mode = Process.get(:mode)

    res =
      case {req.method, header.("x-amz-copy-source")} do
        {:put, nil} ->
          "*" = header.("if-none-match")
          true = String.contains?(req.url.query, "X-Amz-Signature")

          cond do
            old ->
              Req.Response.new(status: 412)

            mode == :deny_put and header.(@marker) == "previous" ->
              error(403, "SignatureDoesNotMatch")

            header.("content-type") == "text/plain" ->
              Req.Response.new(status: 403)

            true ->
              save(path, req.body, header)
          end

        {:put, src} ->
          Process.put(:copies, Process.get(:copies, 0) + 1)
          "*" = header.("if-none-match")
          "REPLACE" = header.("x-amz-metadata-directive")
          source = Process.get("/" <> String.trim_leading(URI.decode(src), "/"))

          cond do
            old && mode == :lost ->
              %Req.TransportError{reason: :timeout}

            old && mode == :unavailable ->
              error(503, "SlowDown")

            old && mode == :ignore_condition ->
              save(path, source.body, header)

            old ->
              if mode == :overwrite, do: save(path, source.body, header)
              error(412, "PreconditionFailed")

            header.("x-amz-copy-source-if-match") != @source ->
              error(412, "PreconditionFailed")

            true ->
              save(path, source.body, header)
          end

        {:get, nil} ->
          if mode == :after_error and Process.get(:copies) == 1, do: raise("reflected-secret")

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

  defp error(status, code) do
    Req.Response.new(
      status: status,
      headers: [
        {"x-amz-request-id", "0123456789ABCDEF"},
        {"etag", "reflected-secret"},
        {"content-type", "application/xml"},
        {@marker, "reflected-secret"},
        {"location", "?X-Amz-Signature=reflected-secret"}
      ],
      body: "<Error><Code>#{code}</Code><Message>Authorization reflected-secret</Message></Error>"
    )
  end

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp save(path, bytes, header) do
    headers = for name <- ["content-type", @marker], value = header.(name), do: {name, value}
    etag = if bytes == "old-object", do: @old, else: @source
    stored = Req.Response.new(status: 200, headers: [{"etag", etag} | headers], body: bytes)
    Process.put(path, stored)
    %{stored | body: ""}
  end
end
