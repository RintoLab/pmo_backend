Code.require_file("copy_probe.exs", __DIR__)

Logger.configure(level: :none)
if CopyProbe.probe(System.get_env()) != :ok, do: System.halt(1)
