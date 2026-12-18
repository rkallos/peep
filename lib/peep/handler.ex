defmodule Peep.Handler do
  @moduledoc false

  use Peep.Boundary, deps: [Peep.Persistent, Peep.Storage, Telemetry.Metrics]

  @compile {:inline, keep?: 3, fetch_measurement: 3}

  import Peep.Persistent, only: [persistent: 1]

  require Peep.Handler.Config
  require Peep.Handler.Metric

  alias Peep.Handler.Config
  alias Peep.Handler.Metric

  def attach(
        persistent(
          name: name,
          events_to_metrics: metrics_by_event,
          storage: {storage_mod, storage}
        )
      ) do
    insert_shape = Peep.Storage.insert_shape(storage_mod)
    handler_fn = handler_fn(insert_shape)

    for {event_name, metrics} <- metrics_by_event do
      :ok =
        :telemetry.attach(
          handler_id(event_name, name),
          event_name,
          handler_fn,
          Config.new(metrics, insert_shape, storage_mod, storage)
        )
    end

    :ok
  end

  defp handler_fn(:batched), do: &__MODULE__.handle_event_batched/4
  defp handler_fn(:per_metric), do: &__MODULE__.handle_event/4

  def detach(peep_name) do
    for %{id: {__MODULE__, ^peep_name, _event_name} = id} <- :telemetry.list_handlers([]) do
      :telemetry.detach(id)
    end

    :ok
  end

  defp handler_id(event_name, peep_name) do
    {__MODULE__, peep_name, event_name}
  end

  def handle_event(
        _event,
        measurements,
        metadata,
        Config.handler_config(
          metrics: metrics,
          storage: storage,
          resolve: resolve,
          insert: insert_metric,
          tag_fns: tag_fns
        )
      ) do
    resolved = resolve.(storage)
    tag_results = compute_tags(tag_fns, metadata)
    store_metrics(metrics, measurements, metadata, resolved, tag_results, insert_metric)
  end

  def handle_event_batched(
        _event,
        measurements,
        metadata,
        Config.handler_config(
          metrics: metrics,
          batch: batch,
          storage: storage,
          resolve: resolve,
          insert: insert_metrics,
          tag_fns: tag_fns
        )
      ) do
    resolved = resolve.(storage)
    tag_results = compute_tags(tag_fns, metadata)
    insert_metrics.(resolved, tag_results, build_batch(metrics, measurements, metadata, batch))
  end

  for size <- 1..8 do
    tag_fns = Macro.generate_arguments(size, __MODULE__)
    tags = for tag_fn <- tag_fns, do: quote(do: unquote(tag_fn).(var!(metadata)))

    defp compute_tags({unquote_splicing(tag_fns)}, metadata), do: {unquote_splicing(tags)}
  end

  defp compute_tags(tag_fns, metadata),
    do: compute_tags(tag_fns, metadata, tuple_size(tag_fns) - 1, [])

  defp compute_tags(_tag_fns, _metadata, -1, acc) do
    List.to_tuple(acc)
  end

  defp compute_tags(tag_fns, metadata, idx, acc) do
    compute_tags(tag_fns, metadata, idx - 1, [elem(tag_fns, idx).(metadata) | acc])
  end

  defp store_metrics([], _measurements, _metadata, _data, _tag_results, _insert), do: :ok
  defp build_batch([], _measurements, _metadata, acc), do: acc

  # Order matters; literal :no_keep and :counter clauses must precede the catch-alls.
  clause_order = [
    %{keep?: false, counter?: true},
    %{keep?: false, counter?: false},
    %{keep?: true, counter?: true},
    %{keep?: true, counter?: false}
  ]

  # Dialyzer sees the `if true` and `case 1` the template leaves before the compiler folds them.
  @dialyzer {:no_match, store_metrics: 6, build_batch: 4}

  for %{keep?: keep?, counter?: counter?} <- clause_order do
    type = if counter?, do: :counter, else: quote(do: _)
    keep = if keep?, do: quote(do: var!(keep)), else: :no_keep
    measurement = if counter?, do: quote(do: _), else: quote(do: var!(measurement))

    kept? =
      if keep?,
        do: quote(do: keep?(var!(keep), var!(metadata), var!(measurements))),
        else: true

    value =
      if counter?,
        do: 1,
        else: quote(do: fetch_measurement(var!(measurement), var!(measurements), var!(metadata)))

    defp store_metrics(
           [
             Metric.handler_metric(
               type: unquote(type),
               id: id,
               metric: metric,
               keep: unquote(keep),
               measurement: unquote(measurement),
               tag_idx: tag_idx
             )
             | rest
           ],
           measurements,
           metadata,
           data,
           tag_results,
           insert
         ) do
      if unquote(kept?) do
        case unquote(value) do
          value when is_number(value) ->
            insert.(data, id, metric, value, elem(tag_results, tag_idx))

          _ ->
            nil
        end
      end

      store_metrics(rest, measurements, metadata, data, tag_results, insert)
    end

    defp build_batch(
           [
             Metric.handler_metric(
               type: unquote(type),
               id: id,
               metric: metric,
               keep: unquote(keep),
               measurement: unquote(measurement),
               tag_idx: tag_idx
             )
             | rest
           ],
           measurements,
           metadata,
           acc
         ) do
      acc =
        if unquote(kept?) do
          case unquote(value) do
            value when is_number(value) -> [{id, metric, value, tag_idx} | acc]
            _ -> acc
          end
        else
          acc
        end

      build_batch(rest, measurements, metadata, acc)
    end
  end

  defp keep?(keep, metadata, measurement) when is_function(keep, 2),
    do: keep.(metadata, measurement)

  defp keep?(keep, metadata, _measurement) when is_function(keep, 1), do: keep.(metadata)

  defp fetch_measurement(measurement, measurements, metadata) do
    case measurement do
      nil ->
        nil

      fun when is_function(fun, 1) ->
        fun.(measurements)

      fun when is_function(fun, 2) ->
        fun.(measurements, metadata)

      key ->
        case measurements do
          %{^key => value} -> value
          _ -> 1
        end
    end
  end
end
