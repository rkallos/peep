defmodule Peep.Handler.Config do
  # The configuration attached to a telemetry handler via `:telemetry.attach/4`.
  #
  # Built once per event during `Peep.EventHandler.attach/1`, compiling raw
  # Telemetry.Metrics definitions into an optimized form:
  #
  #   * `metrics` — a list of `Peep.Handler.Metric` records, one per metric
  #     definition attached to this event. For a backend implementing
  #     `c:Peep.Storage.insert_metrics/3`, the metrics whose batch item is in
  #     `batch` are left out.
  #
  #   * `batch`: for a backend implementing `c:Peep.Storage.insert_metrics/3`,
  #     the batch items that are the same for every event, which are those of
  #     counters without a `keep` filter. The batch of an event is built on top
  #     of this list, so these items are never rebuilt.
  #
  #   * `storage` — the storage state term (e.g. an ETS table id). Passed to
  #     `resolve` to get the resolved handle for the current scheduler.
  #
  #   * `resolve` and `insert`: the backend's `resolve/1`, and its
  #     `insert_metric/5` or `insert_metrics/3`, captured as functions. Calling
  #     `storage_mod.resolve(storage)` with the module in a variable looks the
  #     function up on every call. Calling a captured function does not.
  #
  #   * `tag_fns` — a tuple of tag-computing functions, deduplicated across
  #     metrics that share the same `tags`/`tag_values` configuration. Evaluated
  #     once per event; each metric accesses its result in O(1) by `tag_idx`.
  @moduledoc false

  require Record
  require Peep.Handler.Metric

  alias Peep.Handler.Metric

  Record.defrecord(:handler_config, [:metrics, :batch, :storage, :resolve, :insert, :tag_fns])

  @type t ::
          record(:handler_config,
            metrics: [Metric.t()],
            batch: [{Peep.metric_id(), Telemetry.Metrics.t(), 1, non_neg_integer()}],
            storage: term(),
            resolve: (term() -> term()),
            insert: function(),
            tag_fns: tuple()
          )

  @doc """
  Compiles a list of `{metric, id}` pairs into a handler config record.

  Metrics that share the same `tags`/`tag_values` configuration are assigned
  the same `tag_idx`, so their tag function is evaluated only once per event.
  """
  @spec new(
          [{Telemetry.Metrics.t(), Peep.metric_id()}],
          :batched | :per_metric,
          module(),
          term()
        ) :: t()
  def new(metrics, insert_shape, storage_mod, storage) do
    {tag_fn_indices, _} =
      Enum.reduce(metrics, {%{}, 0}, fn {metric, _id}, {map, next_idx} ->
        key = tag_fn_key(metric)

        case map do
          %{^key => _} -> {map, next_idx}
          _ -> {Map.put(map, key, next_idx), next_idx + 1}
        end
      end)

    tag_fns =
      tag_fn_indices
      |> Enum.sort_by(fn {_key, idx} -> idx end)
      |> Enum.map(fn {{tag_values, tags}, _idx} -> compile_tag_fn(tag_values, tags) end)
      |> List.to_tuple()

    handler_metrics =
      Enum.map(metrics, fn {metric, id} ->
        tag_idx = Map.fetch!(tag_fn_indices, tag_fn_key(metric))
        Metric.new(metric, id, tag_idx)
      end)

    {handler_metrics, batch, insert} =
      case insert_shape do
        :batched ->
          {counters, rest} = Enum.split_with(handler_metrics, &counter_without_keep?/1)
          {rest, Enum.map(counters, &batch_item/1), &storage_mod.insert_metrics/3}

        :per_metric ->
          {handler_metrics, [], &storage_mod.insert_metric/5}
      end

    handler_config(
      metrics: handler_metrics,
      batch: batch,
      storage: storage,
      resolve: &storage_mod.resolve/1,
      insert: insert,
      tag_fns: tag_fns
    )
  end

  defp counter_without_keep?(Metric.handler_metric(type: type, keep: keep)),
    do: type == :counter and keep == :no_keep

  defp batch_item(Metric.handler_metric(id: id, metric: metric, tag_idx: tag_idx)),
    do: {id, metric, 1, tag_idx}

  defp tag_fn_key(metric), do: {metric.tag_values, metric.tags}

  defp compile_tag_fn(_tag_values, []), do: fn _metadata -> %{} end
  defp compile_tag_fn(_tag_values, tags) when is_function(tags, 1), do: tags
  defp compile_tag_fn(tag_values, keys), do: take_fn(tag_values, Enum.uniq(keys))

  # Each function returns `Map.take(tag_values.(metadata), keys)`. A map that
  # holds the keys and nothing else is returned as it is, which saves building
  # a copy of it.
  defp take_fn(tag_values, [k1]) do
    fn metadata ->
      case tag_values.(metadata) do
        %{^k1 => _} = tags when map_size(tags) == 1 -> tags
        %{^k1 => v1} -> %{k1 => v1}
        _ -> %{}
      end
    end
  end

  defp take_fn(tag_values, [k1, k2] = keys) do
    fn metadata ->
      case tag_values.(metadata) do
        %{^k1 => _, ^k2 => _} = tags when map_size(tags) == 2 -> tags
        %{^k1 => v1, ^k2 => v2} -> %{k1 => v1, k2 => v2}
        other -> Map.take(other, keys)
      end
    end
  end

  defp take_fn(tag_values, keys) do
    size = length(keys)

    fn metadata ->
      tags = tag_values.(metadata)

      if map_size(tags) == size and has_keys?(tags, keys),
        do: tags,
        else: Map.take(tags, keys)
    end
  end

  defp has_keys?(_map, []), do: true
  defp has_keys?(map, [key | rest]), do: is_map_key(map, key) and has_keys?(map, rest)
end
