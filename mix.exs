defmodule MatterEx.MixProject do
  use Mix.Project

  def project do
    [
      app: :matter_ex,
      version: "0.5.0",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      description: "A Matter (smart home) protocol stack in pure Elixir",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      package: package(),
      source_url: "https://github.com/TomHoenderdos/matter_ex",
      homepage_url: "https://github.com/TomHoenderdos/matter_ex",
      docs: [
        main: "readme",
        extras: ["README.md", "CHANGELOG.md", "docs/advanced-matter-ids.md", "LICENSE"]
      ]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => "https://github.com/TomHoenderdos/matter_ex"},
      files: ~w(lib docs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  def application do
    [
      extra_applications: [:logger, :public_key]
    ]
  end

  defp deps do
    [
      {:ex_doc, ">= 0.0.0", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
