if Mix.env() != :prod and Code.ensure_loaded?(Boundary) do
  defmodule Peep.Boundary do
    @moduledoc false
    use Boundary, top_level?: true, check: [in: false, out: false]

    defmacro __using__(opts) do
      quote do
        use Boundary, unquote(opts)
      end
    end
  end
else
  defmodule Peep.Boundary do
    @moduledoc false
    defmacro __using__(_opts), do: nil
  end
end
