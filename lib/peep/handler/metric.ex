defmodule Peep.Handler.Metric do
  # A pre-compiled representation of a single metric within a telemetry handler.
  #
  # Each record captures everything needed to store a sample in the hot path:
  #
  #   * `type` — `:counter` or `:other`. Counters are special-cased: they always
  #     store value `1` and skip measurement lookup entirely.
  #
  #   * `id` and `metric`: the metric id and struct, passed to the storage
  #     backend with each sample.
  #
  #   * `keep` — the keep filter, or `:no_keep` when absent. Splitting `:no_keep`
  #     from function-valued keeps lets `store_metrics` clause-match into four
  #     fast paths (counter/other × keep/no_keep).
  #
  #   * `measurement` — the measurement key, or a 1-/2-arity function. Stored
  #     verbatim from the metric struct so `fetch_measurement` can extract the
  #     value from the measurements map without re-traversing the metric.
  #
  #   * `tag_idx` — index into the pre-computed tag results tuple. Metrics that
  #     share the same `tags`/`tag_values` configuration share a single tag
  #     function (deduplicated during `Peep.Handler.Config.new/3`), and `tag_idx`
  #     points to the result of that shared function, avoiding redundant tag
  #     computation per event.
  @moduledoc false

  require Record

  Record.defrecord(:handler_metric, [
    :type,
    :id,
    :metric,
    :keep,
    :measurement,
    :tag_idx
  ])

  @type t ::
          record(:handler_metric,
            type: :counter | :other,
            id: Peep.metric_id(),
            metric: Telemetry.Metrics.t(),
            keep: :no_keep | (map() -> boolean()) | (map(), term() -> boolean()),
            measurement: atom() | (map() -> number()) | (map(), map() -> number()) | nil,
            tag_idx: non_neg_integer()
          )

  @spec new(Telemetry.Metrics.t(), Peep.metric_id(), non_neg_integer()) :: t()
  def new(metric, id, tag_idx) do
    handler_metric(
      type: metric_type(metric),
      id: id,
      metric: metric,
      keep: keep_value(metric),
      measurement: metric.measurement,
      tag_idx: tag_idx
    )
  end

  defp metric_type(%Telemetry.Metrics.Counter{}), do: :counter
  defp metric_type(_), do: :other

  defp keep_value(%{keep: nil}), do: :no_keep
  defp keep_value(%{keep: keep}), do: keep
end
