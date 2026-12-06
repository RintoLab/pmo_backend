defmodule RintoPMO.ApprovalSidecar do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias RintoPMO.Notify.ApprovalListeners

  def script(kind) when kind in [:approval, :binding] do
    Path.expand("../../../../test_support/notify_#{kind}_sidecar.cjs", __DIR__)
  end

  def listen do
    path = Path.join(System.tmp_dir!(), "pmo-#{Ecto.UUID.generate()}.sock")
    on_exit(fn -> File.rm(path) end)

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {:local, path}, active: false, packet: :line])

    {path, listener}
  end

  def start do
    start_supervised!(%{
      id: ApprovalListeners,
      start: {Supervisor, :start_link, [ApprovalListeners.children(), [strategy: :one_for_one]]},
      type: :supervisor
    })
  end

  def accept(listener) do
    assert {:ok, socket} = :gen_tcp.accept(listener, 2_000)
    {socket, read(socket)}
  end

  def send_click(socket, message_id, value, form_value \\ %{}) do
    event = %{
      context: %{open_message_id: message_id},
      action: %{tag: "button", value: value, form_value: form_value}
    }

    assert :ok = :gen_tcp.send(socket, [Jason.encode!(event), "\n"])
  end

  def read(socket) do
    assert {:ok, line} = :gen_tcp.recv(socket, 0, 3_000)
    Jason.decode!(line)
  end

  def click(socket, message_id, value, form_value \\ %{}) do
    send_click(socket, message_id, value, form_value)
    read(socket)["toast"]
  end
end
