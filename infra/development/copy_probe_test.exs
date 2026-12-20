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

  test "validates an absent target, source condition, fresh COPY and staged PUT replay" do
    log = probe(:normal, :ok)
    assert log =~ "step=fresh_target_absent phase=response status=404"
    assert log =~ "step=wrong_source_copy matches_source_etag=false"
    assert log =~ "step=wrong_source_copy phase=response status=412"
    assert log =~ "step=wrong_source_check phase=response status=404"
    assert log =~ "step=fresh_copy matches_source_etag=true"
    assert log =~ "step=fresh_copy phase=response status=200"

    assert log =~
             "step=fresh_check phase=response status=200 bytes=10 sha256=#{digest("%PDF-probe")}"

    assert log =~ "step=replay_put phase=response status=412"
    assert log =~ "step=range phase=response status=206"
  end

  test "does not insist on a specific status for an explicit source precondition error" do
    log = probe(:source_conflict, :ok)
    assert log =~ "step=wrong_source_copy phase=response status=409"
    assert log =~ "xml_code=PreconditionFailed"
  end

  test "records a denied source PUT without logging reflected credentials" do
    log = probe(:deny_put)
    assert log =~ "step=source_put phase=response status=403"
    assert log =~ "request_id=0123456789ABCDEF etag=redacted type=application/xml marker=redacted"
    assert log =~ "xml_code=SignatureDoesNotMatch"
    refute log =~ "step=wrong_source_copy"
  end

  test "a target that is not demonstrably absent stops before COPY" do
    log = probe(:target_present)
    assert log =~ "step=fresh_target_absent phase=response status=200"
    refute log =~ "step=wrong_source_copy"
    refute Process.get(:copies)
  end

  test "a successful wrong-source COPY stops before any further write" do
    log = probe(:ignore_source)
    assert log =~ "step=wrong_source_copy phase=response status=200"
    refute log =~ "step=fresh_copy"
    assert Process.get(:copies) == 1
  end

  test "an authorization error is not a rejected source precondition" do
    log = probe(:deny_copy)
    assert log =~ "step=wrong_source_copy phase=response status=403"
    assert log =~ "xml_code=AccessDenied"
    refute log =~ "step=fresh_copy"
    assert Process.get(:copies) == 1
  end

  test "does not retry 503 or lost COPY responses" do
    for {mode, expected} <- [
          {:unavailable, "phase=response status=503"},
          {:lost, "phase=no_response reason=timeout"}
        ] do
      Process.delete(:copies)
      log = probe(mode)
      assert log =~ "step=wrong_source_copy #{expected}"
      assert Process.get(:copies) == 1
      refute log =~ "step=fresh_copy"
    end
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

            mode == :deny_put ->
              error(403, "SignatureDoesNotMatch")

            header.("content-type") == "text/plain" ->
              Req.Response.new(status: 403)

            true ->
              save(path, req.body, header)
          end

        {:put, src} ->
          Process.put(:copies, Process.get(:copies, 0) + 1)
          nil = old
          nil = header.("if-none-match")
          "REPLACE" = header.("x-amz-metadata-directive")
          source = Process.get("/" <> String.trim_leading(URI.decode(src), "/"))

          cond do
            mode == :lost ->
              %Req.TransportError{reason: :timeout}

            mode == :unavailable ->
              error(503, "SlowDown")

            mode == :deny_copy ->
              error(403, "AccessDenied")

            mode == :ignore_source ->
              save(path, source.body, header)

            header.("x-amz-copy-source-if-match") != @source ->
              error(if(mode == :source_conflict, do: 409, else: 412), "PreconditionFailed")

            true ->
              save(path, source.body, header)
          end

        {:get, nil} ->
          case header.("range") do
            nil when mode == :target_present ->
              Req.Response.new(status: 200, body: "reflected-secret")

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
    stored = Req.Response.new(status: 200, headers: [{"etag", @source} | headers], body: bytes)
    Process.put(path, stored)
    %{stored | body: ""}
  end
end
