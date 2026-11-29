defmodule RintoPMO.DevProxy.MixProject do
  use Mix.Project

  def project do
    [app: :pmo_dev_proxy, version: "0.0.0", deps: [{:tidewave, "0.9.2"}]]
  end
end
