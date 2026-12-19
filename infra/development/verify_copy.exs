Code.require_file("copy_probe.exs", __DIR__)

try do
  target = CopyProbe.target!(System.get_env())
  Logger.configure(level: :none)
  {:ok, _} = Application.ensure_all_started(:ex_oss)
  CopyProbe.verify(target)
catch
  _, _ ->
    IO.puts(:stderr, "storage probe failed or inconclusive; stop and preserve the test bucket")
    System.halt(1)
end
