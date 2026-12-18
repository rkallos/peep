defmodule Peep do
  @moduledoc """
  `Telemetry.Metrics` reporter supporting Statsd and Prometheus.

  To use it, start the reporter with `start_link/1`, providing a list of
  `Telemetry.Metrics` metric definitions in a Keyword list matching the schema
  specified in `Peep.Options`:

      import Telemetry.Metrics

      Peep.start_link([
        name: :my_peep,
        metrics: [
          counter("http.request.count"),
          sum("http.request.payload_size"),
          last_value("vm.memory.total"),
          distribution("http.request.latency")
        ]
      ])

  To emit Statsd metrics, `Peep` supports both UDP and Unix Domain Sockets.

  ## Why another `Telemetry.Metrics` library?

  Both `TelemetryMetricsStatsd` and `TelemetryMetrics.Prometheus` are great
  choices for emitting telemetry. However, `Peep` makes several different
  choices that may not be as general-purpose as either of those libraries.

  ### No sampled metrics

  Sampling is a popular approach to reduce the amount of Statsd data flowing out
  of a service, but naive sampling dramatically reduces visibility into the
  shapes of distributions. `Peep` represents distributions using histograms,
  using a small exponential function by default. This sacrifices some
  granularity on individual samples, but one usually doesn't mind too much if a
  sample value of `95` is rounded to `100`, or if `950` is rounded to `1000`.
  These histograms are emitted to statsd using the optional sample rate of
  `1/$count`.

  `Peep` uses `:atomics` stored in `:ets` for performance. New `:atomics` arrays
  are created when a metric with a new set of tags is observed, so there is a
  slight overhead when handling the first telemetry event with a distinct set of
  tags. `Peep` reporter processes are not involved in the handling of any
  `:telemetry` events, so there's no chance of a single process becoming a
  bottleneck.

  ### Distributions are aggregated immediately

  This is a consequence of choosing to represent distributions as
  histograms. There is no step in `Peep`'s processing where samples are
  aggregated in large batches. This leads to a flatter performance profile when
  scaling up.

  ### Statsd packets are stuffed

  This is something that is not (at the time of writing) supported by
  `TelemetryMetricsStatsd`, but the need for stuffing packets became pretty
  clear when handling tens of thousands of telemetry events every second. During
  each reporting period, metrics collected by a `Peep` reporter will be
  collected into a minimum number of packets. Users can set the maximum packet
  size in `Peep.Options`.

  ## Supported `:reporter_options`

  ### `:prometheus_type`

  When using `Telemetry.Metrics.sum/2` or `Telemetry.Metrics.last_value/2`, you
  can use this option to define the Prometheus type used by the metric. By
  default, `sum/2` uses `counter` and `last_value/2` uses `gauge`. It can be
  useful when some values are already precomputed, for example presummed
  socket stats.

  ### `:peep_export_conversion_factor`

  A positive number that scales the values of a `Telemetry.Metrics.sum/2`,
  `Telemetry.Metrics.last_value/2` or `Telemetry.Metrics.distribution/2` when
  they are exported.

  For example, to store durations as nanoseconds and report them as seconds:

      distribution("http.request.duration",
        unit: :nanosecond,
        reporter_options: [
          max_value: 60_000_000_000,
          peep_export_conversion_factor: 1.0e-9
        ]
      )

  Note: Unlike this option, setting [`:unit`](`m:Telemetry.Metrics#module-converting-units`)
  in a `Telemetry.Metrics` struct does affect Peep's storage of distributions.
  The recommendation is to store distribution sample measurements in a
  granularity fine enough to spread most of the distribution over several
  buckets, then to set `:peep_export_conversion_factor`.
  """

  use Peep.Boundary,
    deps: [Logger, NimbleOptions, Telemetry.Metrics],
    exports: [Options, Prometheus, {Storage, :all}, {Buckets, :all}]

  use GenServer

  require Logger
  require Peep.Persistent

  alias Peep.Handler
  alias Peep.Options
  alias Peep.Statsd

  defmodule State do
    @moduledoc false
    defstruct name: nil,
              interval: nil,
              statsd_opts: nil,
              statsd_state: nil
  end

  @type metric_id() :: non_neg_integer()

  def child_spec(options) do
    %{id: peep_name!(options), start: {__MODULE__, :start_link, [options]}}
  end

  def start_link(options) do
    case Options.validate(options) do
      {:ok, options} ->
        GenServer.start_link(__MODULE__, options, name: options.name)

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Returns measurements about the size of a running Peep's storage, in number of
  ETS elements and in bytes of memory.
  """
  @spec storage_size(atom()) :: %{size: non_neg_integer(), memory: non_neg_integer()}
  def storage_size(name) do
    case Peep.Persistent.storage(name) do
      {storage_mod, storage} ->
        measurements = storage_mod.storage_size(storage)

        Peep.Telemetry.storage_size(measurements, name, storage_mod)

        measurements

      _ ->
        nil
    end
  end

  @doc """
  Sends StatsD metrics now, without waiting for the next flush interval.

  Returns `:ok` once the packets are sent. Does nothing if the worker has no
  `:statsd` options.
  """
  @spec statsd_flush(GenServer.server()) :: :ok
  def statsd_flush(peep) do
    GenServer.call(peep, :statsd_flush)
  end

  @doc """
  Fetches all metrics from the worker. Called when preparing Prometheus or
  StatsD data.
  """
  def get_all_metrics(name) do
    case Peep.Persistent.fetch(name) do
      Peep.Persistent.persistent(
        storage: {storage_mod, storage},
        ids_to_metrics: ids_to_metrics,
        global_tags: global_tags
      ) ->
        storage_mod.get_all_metrics(storage, ids_to_metrics)
        |> extend_with(global_tags)

      _ ->
        nil
    end
  end

  defp extend_with(metrics, tags) when tags == %{}, do: metrics

  defp extend_with(metrics, global_tags) do
    Map.new(metrics, fn {metric, measurements} ->
      updated =
        Map.new(measurements, fn {tags, val} ->
          {Map.merge(global_tags, tags), val}
        end)

      {metric, updated}
    end)
  end

  @doc """
  Removes metrics whose metadata contains the specified tag patterns.

  Example inputs:

  - `[%{foo: :bar}, %{baz: :quux}]` removes metrics with `foo == :bar` OR `baz == :quux`
  - `[%{foo: :bar, baz: :quux}]` removes metrics with `foo == :bar` AND `baz == :quux`
  - `[%{foo: :one}, %{foo: :two}]` removes metrics with `foo == :one` OR `foo == :two`
  """
  def prune_tags(name, tags_patterns) do
    case Peep.Persistent.storage(name) do
      {storage_mod, storage} ->
        storage_mod.prune_tags(storage, tags_patterns)

      _ ->
        nil
    end
  end

  def allow_metric?(%Telemetry.Metrics.Summary{} = metric) do
    Logger.warning("The summary metric type is unsupported. Dropping #{inspect(metric.name)}")
    false
  end

  def allow_metric?(%Telemetry.Metrics.Distribution{} = metric) do
    valid_option?(metric, :max_value, &is_number/1, "a number") and
      valid_conversion_factor?(metric)
  end

  def allow_metric?(%Telemetry.Metrics.Counter{}) do
    true
  end

  def allow_metric?(metric) do
    valid_conversion_factor?(metric)
  end

  defp valid_conversion_factor?(metric) do
    valid_option?(
      metric,
      :peep_export_conversion_factor,
      &(is_number(&1) and &1 > 0),
      "a positive number"
    )
  end

  defp valid_option?(%{name: name, reporter_options: opts}, key, valid?, expected) do
    value = Keyword.get(opts, key)

    case is_nil(value) or valid?.(value) do
      true ->
        true

      false ->
        Logger.warning(
          "#{inspect(key)} in reporter_options must be #{expected}. Dropping #{inspect(name)}"
        )

        false
    end
  end

  # callbacks

  @impl true
  def init(%Options{name: name} = options) do
    Process.flag(:trap_exit, true)
    cleanup(name)

    storage = new_storage(options.storage)
    peep_persistent = Peep.Persistent.new(options, storage)
    :ok = Peep.Storage.register_metrics(storage, Peep.Persistent.ids_to_metrics(peep_persistent))
    :ok = Peep.Persistent.store(peep_persistent)

    :ok = Handler.attach(peep_persistent)
    :telemetry.persist()

    statsd_opts = options.statsd

    statsd_state =
      if statsd_opts do
        set_statsd_timer(statsd_opts[:flush_interval_ms])
        Statsd.make_state(statsd_opts)
      else
        nil
      end

    state = %State{
      name: name,
      statsd_opts: statsd_opts,
      statsd_state: statsd_state
    }

    {:ok, state}
  rescue
    exception ->
      cleanup(name)
      reraise exception, __STACKTRACE__
  end

  @impl true
  def handle_call(:statsd_flush, _from, state) do
    {:reply, :ok, flush_statsd(state)}
  end

  @impl true
  def handle_info(:statsd_flush, %State{statsd_state: nil} = state) do
    {:noreply, state}
  end

  def handle_info(:statsd_flush, %State{statsd_opts: statsd_opts} = state) do
    new_state = flush_statsd(state)
    set_statsd_timer(statsd_opts[:flush_interval_ms])
    {:noreply, new_state}
  end

  def handle_info(_msg, state) do
    # In particular, OTP can sometimes leak `:inet_reply` messages when a UDS datagram
    # socket blocks, and Peep should not terminate the server and lose state when that
    # happens.
    #
    # https://github.com/rkallos/peep/pull/17
    # https://github.com/erlang/otp/issues/8989
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, %State{name: name}) do
    cleanup(name)
  end

  # private

  defp new_storage(:default), do: {Peep.Storage.ETS, Peep.Storage.ETS.new([])}
  defp new_storage(:striped), do: {Peep.Storage.Striped, Peep.Storage.Striped.new([])}
  defp new_storage({mod, opts}) when is_atom(mod), do: {mod, mod.new(opts)}

  defp cleanup(name) do
    Peep.Persistent.erase(name)
    Handler.detach(name)
  end

  defp flush_statsd(%State{statsd_state: nil} = state), do: state

  defp flush_statsd(%State{name: name, statsd_state: statsd_state} = state) do
    new_statsd_state =
      Peep.get_all_metrics(name)
      |> Statsd.make_and_send_packets(statsd_state)

    %State{state | statsd_state: new_statsd_state}
  end

  defp set_statsd_timer(interval) do
    Process.send_after(self(), :statsd_flush, interval)
  end

  defp peep_name!(options) do
    Keyword.get(options, :name) || raise(ArgumentError, "a name must be provided")
  end
end
