defmodule RintoPMO.References.WebConvertPurityTest do
  use ExUnit.Case, async: false

  alias RintoPMO.References.{Resolver, Web}

  @id "01936f2a-1c4e-7c3a-9f1b-2d4e6a8b0c15"
  @doc_id "01936f2a-1c4e-7c3a-9f1b-2d4e6a8b0c10"

  setup do
    previous = Application.fetch_env(:rinto_pmo, :reference_origin)

    on_exit(fn ->
      case previous do
        {:ok, origin} -> Application.put_env(:rinto_pmo, :reference_origin, origin)
        :error -> Application.delete_env(:rinto_pmo, :reference_origin)
      end
    end)

    :ok
  end

  test "missing runtime origin fails first with reference_origin_not_configured for all inputs" do
    Application.delete_env(:rinto_pmo, :reference_origin)

    for input <- [
          "rinto://document/#{@id}",
          "https://pmo.example.test:8443/r/document/#{@id}",
          "rinto://fact/#{@id}",
          "",
          "not-a-link"
        ] do
      assert {:error, :reference_origin_not_configured} = Web.convert(input)
    end
  end

  test "default port 443 is omitted in output and equivalent to implicit HTTPS port" do
    {:ok, origin} = Web.parse_origin("https://PMO.Example.Test:443/")
    Application.put_env(:rinto_pmo, :reference_origin, origin)

    expected = %{
      type: "document",
      id: @id,
      uri: "rinto://document/#{@id}",
      web_url: "https://pmo.example.test/r/document/#{@id}"
    }

    assert {:ok, ^expected} = Web.convert("rinto://document/#{@id}")
    assert {:ok, ^expected} = Web.convert("https://pmo.example.test/r/document/#{@id}")
    assert {:ok, ^expected} = Web.convert("https://PMO.EXAMPLE.TEST:443/r/document/#{@id}")
    assert {:ok, ^expected} = Web.convert("https://pmo.example.test:443/documents/#{@id}")

    assert {:error, :invalid_link_address} =
             Web.convert("https://pmo.example.test:8443/r/document/#{@id}")
  end

  test "loopback TCP sentinel observes zero inbound connections on success and failure inputs" do
    test_pid = self()
    {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(listen_socket)

    on_exit(fn -> :gen_tcp.close(listen_socket) end)

    start_supervised!(
      {Task,
       fn ->
         case :gen_tcp.accept(listen_socket) do
           {:ok, sock} ->
             send(test_pid, {:sentinel_hit, port})
             :gen_tcp.close(sock)

           {:error, _closed} ->
             :ok
         end
       end}
    )

    {:ok, origin} = Web.parse_origin("https://127.0.0.1:#{port}")
    Application.put_env(:rinto_pmo, :reference_origin, origin)

    assert {:ok, %{type: "document", id: @id}} = Web.convert("rinto://document/#{@id}")

    assert {:ok, %{type: "document", id: @id}} =
             Web.convert("https://127.0.0.1:#{port}/r/document/#{@id}")

    assert {:ok, %{type: "block", id: @id}} =
             Web.convert("https://127.0.0.1:#{port}/documents/#{@doc_id}?block=#{@id}")

    assert {:error, :invalid_link_address} = Web.convert("https://127.0.0.1:#{port}/unknown")

    assert {:error, :invalid_link_address} =
             Web.convert("http://127.0.0.1:#{port}/r/document/#{@id}")

    assert {:error, :unsupported_link_type} =
             Web.convert("https://127.0.0.1:#{port}/r/fact/#{@id}")

    Application.delete_env(:rinto_pmo, :reference_origin)

    assert {:error, :reference_origin_not_configured} =
             Web.convert("https://127.0.0.1:#{port}/r/document/#{@id}")

    refute_receive {:sentinel_hit, _}, 50
  end

  test "independent tracer captures Resolver in positive control and sees zero Resolver calls in Web.convert/1" do
    tracer = start_supervised!({Agent, fn -> [] end})
    collector = spawn_link(fn -> trace_loop(tracer) end)

    on_exit(fn ->
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern({Resolver, :_, :_}, false, [:local])
      send(collector, :stop)
    end)

    :erlang.trace_pattern({Resolver, :_, :_}, true, [:local])
    :erlang.trace(self(), true, [:call, {:tracer, collector}])

    # Positive control: verify the independent tracer genuinely captures a real Resolver call.
    assert {:ok, []} = Resolver.resolve([])
    flush_trace(collector, self())

    positive = Agent.get(tracer, & &1)
    assert Enum.any?(positive, &match?({:trace, _, :call, {Resolver, :resolve, [[]]}}, &1))

    # Clear buffer and observe Web.convert/1 across success and all three error classes.
    Agent.update(tracer, fn _ -> [] end)

    for input <- [
          "rinto://draft_book/#{@id}",
          "https://pmo.example.test:8443/r/requirement/#{@id}",
          "https://pmo.example.test:8443/documents/#{@doc_id}?block=#{@id}",
          "https://pmo.example.test:8443/documents/#{@doc_id}?annotation=#{@id}",
          "https://pmo.example.test:8443/documents/#{@doc_id}/proposals/#{@id}",
          "rinto://fact/#{@id}",
          "HTTPS://pmo.example.test:8443/r/document/#{@id}",
          ""
        ] do
      _ = Web.convert(input)
    end

    Application.delete_env(:rinto_pmo, :reference_origin)
    assert {:error, :reference_origin_not_configured} = Web.convert("rinto://document/#{@id}")

    flush_trace(collector, self())
    assert Agent.get(tracer, & &1) == []
  end

  defp trace_loop(tracer) do
    receive do
      {:trace, _, _, _} = event ->
        Agent.update(tracer, &[event | &1])
        trace_loop(tracer)

      {:flush, target, owner, token} ->
        ref = :erlang.trace_delivered(target)
        drain_until_delivered(tracer, ref)
        send(owner, {:flushed, token})
        trace_loop(tracer)

      :stop ->
        :ok
    end
  end

  defp drain_until_delivered(tracer, ref) do
    receive do
      {:trace, _, _, _} = event ->
        Agent.update(tracer, &[event | &1])
        drain_until_delivered(tracer, ref)

      {:trace_delivered, _, ^ref} ->
        :ok
    end
  end

  defp flush_trace(collector, target) do
    token = make_ref()
    send(collector, {:flush, target, self(), token})
    assert_receive {:flushed, ^token}, 1_000
  end
end
