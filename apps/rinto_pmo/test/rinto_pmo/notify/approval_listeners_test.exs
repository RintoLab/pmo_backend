defmodule RintoPMO.Notify.ApprovalListenersTest do
  use RintoPMO.DataCase, async: false

  alias RintoPMO.{ApprovalSidecar, Notify, OSProcess}

  alias RintoPMO.Notify.{
    ApprovalListeners,
    Binding,
    BindingSupervisor,
    Bot,
    Onboarding,
    Retirement
  }

  @secret "synthetic-credential"

  setup do
    previous = Application.get_env(:rinto_pmo, Notify, [])

    Application.put_env(:rinto_pmo, Notify,
      approval_script: ApprovalSidecar.script(:approval),
      binding_script: ApprovalSidecar.script(:binding),
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Application.put_env(:rinto_pmo, Notify, previous) end)
    :ok
  end

  test "startup restores ready bots, including an expired reservation, and skips ineligible bots" do
    {ready, socket} = bot()

    {expired, expired_socket} =
      bot(
        challenge_id: Ecto.UUID.generate(),
        challenge_expires_at: DateTime.add(Notify.now(), -1)
      )

    {busy, _} =
      bot(
        challenge_id: Ecto.UUID.generate(),
        challenge_expires_at: DateTime.add(Notify.now(), 60)
      )

    {testing, _} = bot(state: "testing")
    {deleted, _} = bot(deleted_at: Notify.now())
    {unusable, _} = bot(secret_plaintext: false)
    {malformed, _} = bot(secret: <<255>>)
    ApprovalSidecar.start()
    assert_start(socket, ready)
    assert_start(expired_socket, expired)

    for excluded <- [busy, testing, deleted, unusable, malformed],
        do: refute(OSProcess.running?(approval(excluded)))

    ApprovalListeners.reconcile(ready.id)
    _ = :sys.get_state(ApprovalListeners)
    assert {:error, :timeout} = :gen_tcp.accept(socket, 75)
  end

  test "retesting stops the sidecar, failure remains stopped, a sent test restarts it, and revoke stops it" do
    {bot, listener} = bot()
    ApprovalSidecar.start()
    first = assert_start(listener, bot)
    Req.Test.stub(__MODULE__, &feishu(&1, :fail))

    assert {:ok, %{state: "testing"}} = Onboarding.test_delivery(bot.id, 1)
    assert_closed(first)
    assert %{success: 1} = Oban.drain_queue(queue: :notify)
    assert {:ok, %{state: "blocked"}} = Notify.bot(bot.id)
    refute OSProcess.running?(approval(bot))

    Req.Test.stub(__MODULE__, &feishu(&1, :success))
    assert {:ok, %{state: "testing"}} = Onboarding.test_delivery(bot.id, 1)
    assert %{success: 1} = Oban.drain_queue(queue: :notify)
    assert {:ok, %{state: "ready"}} = Notify.bot(bot.id)
    next = assert_start(listener, bot)

    assert {:ok, %{state: "needs_binding"}} = Onboarding.revoke_binding(bot.id, 1)
    assert_closed(next)
  end

  test "binding replaces the approval connection, then expiry restores it after reaping the binding helper" do
    {bot, listener} = bot()
    ApprovalSidecar.start()
    first = assert_start(listener, bot)

    assert {:ok, %{expires_at: _}} = Binding.begin(bot.id, 1)
    assert_closed(first)
    binding_socket = assert_start(listener, bot)
    assert OSProcess.running?("notify-binding:" <> bot.id)
    refute OSProcess.running?(approval(bot))
    assert {:ok, %{challenge_id: challenge}} = Notify.bot(bot.id)
    assert is_binary(challenge)
    assert [{_, binding, :worker, _}] = DynamicSupervisor.which_children(BindingSupervisor)
    ref = Process.monitor(binding)

    send(binding, :expired)
    assert_receive {:DOWN, ^ref, :process, ^binding, :normal}, 2_000
    assert {:error, :closed} = :gen_tcp.recv(binding_socket, 0, 2_000)
    assert {:ok, %{challenge_id: nil, state: "ready"}} = Notify.bot(bot.id)
    assert_start(listener, bot)
    refute OSProcess.running?("notify-binding:" <> bot.id)
  end

  test "failed binding startup clears the reservation and restores the approval listener" do
    {bot, listener} = bot()
    env = Application.fetch_env!(:rinto_pmo, Notify)
    Application.put_env(:rinto_pmo, Notify, Keyword.put(env, :binding_script, "/no/such/script"))
    ApprovalSidecar.start()
    first = assert_start(listener, bot)

    assert {:error, :binding_helper_unavailable} = Binding.begin(bot.id, 1)
    assert {:error, :closed} = :gen_tcp.recv(first, 0, 2_000)
    assert {:ok, %{challenge_id: nil, state: "ready"}} = Notify.bot(bot.id)
    assert_start(listener, bot)
  end

  test "retirement synchronously reaps the listener and prevents restart" do
    {bot, listener} = bot()
    ApprovalSidecar.start()
    first = assert_start(listener, bot)

    assert {:ok, :deleted} = Retirement.delete(bot.id)
    assert_closed(first)
    assert {:error, :not_found} = Notify.bot(bot.id)
    assert {:error, :timeout} = :gen_tcp.accept(listener, 75)
  end

  test "an abnormal exit backs off and restarts only while the persisted bot is eligible" do
    {bot, listener} = bot()
    ApprovalSidecar.start()
    first = assert_start(listener, bot)

    started_backoff = System.monotonic_time(:millisecond)
    crash(bot)
    assert_closed(first)
    second = assert_start(listener, bot)
    assert System.monotonic_time(:millisecond) - started_backoff >= 500

    Repo.update!(change(bot, state: "blocked"))
    crash(bot)
    assert_closed(second)
    assert {:error, :timeout} = :gen_tcp.accept(listener, 1_300)
  end

  defp bot(overrides \\ []) do
    {path, listener} = ApprovalSidecar.listen()

    bot =
      %Bot{
        name: "Fixture bot",
        state: "ready",
        app_id: path,
        secret: @secret,
        secret_plaintext: true,
        brand: "feishu",
        open_id: "test-user",
        binding_version: 1
      }
      |> struct!(overrides)
      |> Repo.insert!()

    {bot, listener}
  end

  defp approval(bot), do: "notify-approval:" <> bot.id

  defp assert_start(listener, bot) do
    {socket, config} = ApprovalSidecar.accept(listener)
    assert config == %{"app_id" => bot.app_id, "brand" => bot.brand, "secret" => @secret}
    socket
  end

  defp assert_closed(socket), do: assert({:error, :closed} = :gen_tcp.recv(socket, 0, 2_000))

  defp crash(bot) do
    assert {:ok, pid} = OSProcess.whereis(approval(bot))
    ref = Process.monitor(pid)
    assert :ok = OSProcess.kill(pid, :sigkill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
  end

  defp feishu(conn, outcome) do
    case conn.request_path do
      "/open-apis/auth/v3/tenant_access_token/internal" ->
        Req.Test.json(conn, %{code: 0, tenant_access_token: "fixture-token", expire: 3_600})

      "/open-apis/im/v1/messages" when outcome == :success ->
        Req.Test.json(conn, %{code: 0, data: %{message_id: "om-test"}})

      "/open-apis/im/v1/messages" ->
        conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{code: 230_013})
    end
  end
end
