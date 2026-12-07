defmodule PeepTest do
  use ExUnit.Case, async: true

  doctest Peep

  alias Telemetry.Metrics

  test "a worker with non-empty global_tags applies to all metrics" do
    tags = %{foo: "bar", baz: "quux", service: "my-app", env: "production"}
    tag_keys = [:foo, :baz]
    [counter_event, sum_event, gauge_event, dist_event] = [event(), event(), event(), event()]

    counter = Metrics.counter("peep.counter", event_name: counter_event, tags: tag_keys)
    sum = Metrics.sum("peep.sum", event_name: sum_event, measurement: :count, tags: tag_keys)

    last_value =
      Metrics.last_value("peep.gauge",
        event_name: gauge_event,
        measurement: :value,
        tags: tag_keys
      )

    dist =
      Metrics.distribution("peep.dist",
        event_name: dist_event,
        measurement: :value,
        tags: tag_keys,
        reporter_options: [max_value: 100]
      )

    check(
      metrics: [counter, sum, last_value, dist],
      global_tags: tags,
      events: [
        {counter_event, %{}, %{}},
        {sum_event, %{count: 5}, %{}},
        {gauge_event, %{value: 10}, %{}},
        {dist_event, %{value: 15}, %{}}
      ],
      exp_scrape: %{
        counter => %{tags => 1},
        sum => %{tags => 5},
        last_value => %{tags => 10},
        dist => %{tags => Peep.Test.distribution_series(dist, [15])}
      }
    )
  end

  test "event metadata overrides a global tag" do
    event = event()
    counter = Metrics.counter("peep.counter", event_name: event, tags: [:foo, :baz])

    check(
      metrics: [counter],
      global_tags: %{foo: :bar},
      events: [{event, %{}, %{foo: 2137, baz: "quux"}}],
      exp_scrape: %{counter => %{%{foo: 2137, baz: "quux"} => 1}}
    )
  end

  test "Peep process name can be used with Peep.Storage" do
    [counter_event, sum_event] = [event(), event()]
    counter = Metrics.counter("another.peep.counter", event_name: counter_event)
    sum = Metrics.sum("another.peep.sum", event_name: sum_event, measurement: :count)

    check(
      metrics: [counter, sum],
      events: [{counter_event, %{}, %{}}, {sum_event, %{count: 10}, %{}}],
      exp_scrape: %{counter => %{%{} => 1}, sum => %{%{} => 10}}
    )
  end

  @tag capture_log: true
  test "Summary metrics are dropped" do
    [event_one, event_two] = [event(), event()]

    check(
      metrics: [
        Metrics.summary("peep.summary", event_name: event_one),
        Metrics.summary("another.peep.summary", event_name: event_two)
      ],
      exp_scrape: %{},
      exp_no_handlers: [event_one, event_two]
    )
  end

  @tag capture_log: true
  test "metrics with an invalid export conversion factor are dropped" do
    [event_one, event_two, event_three] = [event(), event(), event()]
    factor = &[reporter_options: [peep_export_conversion_factor: &1]]
    kept = Metrics.counter("peep.counter", [event_name: event_three] ++ factor.(:ignored))

    check(
      metrics: [
        Metrics.sum("peep.sum", [event_name: event_one] ++ factor.("1000")),
        Metrics.last_value("peep.gauge", [event_name: event_one] ++ factor.(0)),
        Metrics.distribution("peep.dist", [event_name: event_two] ++ factor.(-0.001)),
        kept
      ],
      events: [{event_one, %{}, %{}}, {event_two, %{}, %{}}, {event_three, %{}, %{}}],
      exp_scrape: %{kept => %{%{} => 1}},
      exp_no_handlers: [event_one, event_two]
    )
  end

  test "Handlers are detached on shutdown" do
    prefix = [:"#{__MODULE__}_shutdown_test"]

    metric =
      Metrics.counter(prefix ++ [:counter])

    {:ok, options} =
      [
        name: :"#{__MODULE__}_shutdown_test",
        metrics: [metric]
      ]
      |> Peep.Options.validate()

    {:ok, pid} = GenServer.start(Peep, options, name: options.name)

    assert length(:telemetry.list_handlers(prefix)) == 1

    GenServer.stop(pid, :shutdown)

    assert [] == :telemetry.list_handlers(prefix)
  end

  test "persistent_term is cleaned up on shutdown" do
    name = :"#{__MODULE__}_persistent_term_cleanup"

    {:ok, options} =
      Peep.Options.validate(name: name, metrics: [Metrics.counter("cleanup.test.counter")])

    {:ok, pid} = GenServer.start(Peep, options, name: options.name)

    assert Peep.Persistent.fetch(name) != nil

    GenServer.stop(pid, :shutdown)

    assert Peep.Persistent.fetch(name) == nil
  end

  defmodule NoInsertStorage do
    def new(_opts), do: nil
  end

  @tag capture_log: true
  test "a Peep that fails to start leaves no persistent_term or handlers behind" do
    name = Peep.Test.fresh_id()
    event = event()

    {:ok, options} =
      Peep.Options.validate(
        name: name,
        metrics: [Metrics.counter("peep.counter", event_name: event)],
        storage: {NoInsertStorage, []}
      )

    assert {:error, {%ArgumentError{}, _stacktrace}} = GenServer.start(Peep, options, name: name)
    assert Peep.Persistent.fetch(name) == nil
    assert :telemetry.list_handlers(event) == []
  end

  test "a Peep restarted after being killed replaces the killed Peep's handlers" do
    name = Peep.Test.fresh_id()
    event = event()
    counter = Metrics.counter("peep.counter", event_name: event)
    {:ok, options} = Peep.Options.validate(name: name, metrics: [counter])

    {:ok, killed} = GenServer.start(Peep, options, name: name)
    ref = Process.monitor(killed)
    Process.exit(killed, :kill)
    assert_receive {:DOWN, ^ref, :process, ^killed, :killed}

    {:ok, pid} = GenServer.start(Peep, options, name: name)
    :telemetry.execute(event, %{}, %{})

    assert Peep.get_all_metrics(name) == %{counter => %{%{} => 1}}
    assert length(:telemetry.list_handlers(event)) == 1

    GenServer.stop(pid, :shutdown)
  end

  test "metrics with a keep are only recorded for matching events" do
    event = event()
    keep = fn metadata -> metadata[:kept] == true end
    metrics = [counter, sum, gauge, unfiltered] = keep_metrics(event, keep)

    check(
      metrics: metrics,
      events: [{event, %{value: 10}, %{kept: true}}, {event, %{value: 99}, %{kept: false}}],
      exp_scrape: %{
        counter => %{%{} => 1},
        sum => %{%{} => 10},
        gauge => %{%{} => 10},
        unfiltered => %{%{} => 2}
      }
    )
  end

  test "a 2-arity keep is passed the event's measurements" do
    event = event()
    parent = self()

    keep = fn metadata, measurements ->
      send(parent, {:keep, metadata, measurements})
      measurements[:value] == 10
    end

    metrics = [counter, sum, gauge, unfiltered] = keep_metrics(event, keep)

    check(
      metrics: metrics,
      events: [{event, %{value: 10}, %{kept: true}}, {event, %{value: 99}, %{kept: true}}],
      exp_scrape: %{
        counter => %{%{} => 1},
        sum => %{%{} => 10},
        gauge => %{%{} => 10},
        unfiltered => %{%{} => 2}
      }
    )

    assert_received {:keep, %{kept: true}, %{value: 10}}
    assert_received {:keep, %{kept: true}, %{value: 99}}
  end

  defp keep_metrics(event, keep) do
    [
      Metrics.counter("peep.counter", event_name: event, keep: keep),
      Metrics.sum("peep.sum", event_name: event, measurement: :value, keep: keep),
      Metrics.last_value("peep.gauge", event_name: event, measurement: :value, keep: keep),
      Metrics.counter("peep.unfiltered", event_name: event)
    ]
  end

  test "tag keys absent from metadata are omitted" do
    [one_event, two_event] = [event(), event()]
    one = Metrics.counter("peep.one", event_name: one_event, tags: [:a])
    two = Metrics.counter("peep.two", event_name: two_event, tags: [:a, :b])

    check(
      metrics: [one, two],
      events: [
        {one_event, %{}, %{a: 1}},
        {one_event, %{}, %{b: 2}},
        {two_event, %{}, %{a: 1, b: 2}},
        {two_event, %{}, %{a: 1}}
      ],
      exp_scrape: %{
        one => %{%{a: 1} => 1, %{} => 1},
        two => %{%{a: 1, b: 2} => 1, %{a: 1} => 1}
      }
    )
  end

  test "Non-numeric values are dropped" do
    [sum_event, gauge_event, dist_event] = [event(), event(), event()]
    sum = Metrics.sum("peep.sum", event_name: sum_event, measurement: :value)
    last_value = Metrics.last_value("peep.gauge", event_name: gauge_event, measurement: :value)
    dist = Metrics.distribution("peep.dist", event_name: dist_event, measurement: :value)

    check(
      metrics: [sum, last_value, dist],
      events: [
        {sum_event, %{value: :foo}, %{}},
        {gauge_event, %{value: "bar"}, %{}},
        {dist_event, %{value: []}, %{}}
      ],
      exp_scrape: %{}
    )
  end

  for storage <- [:default, :striped] do
    @tag capture_log: true
    test "the #{storage} storage can't add a float to a sum" do
      event = event()
      sum = Metrics.sum("peep.sum", event_name: event, measurement: :value)

      check(
        storage: unquote(storage),
        metrics: [sum],
        events: for(value <- [1, 1.5, 1], do: {event, %{value: value}, %{}}),
        exp_scrape: %{sum => %{%{} => 1}},
        exp_no_handlers: [event]
      )
    end
  end

  test "a measurement can be computed from the event's measurements" do
    event = event()
    sum = Metrics.sum("peep.sum", event_name: event, measurement: &(&1.a + &1.b))

    check(
      metrics: [sum],
      events: [{event, %{a: 1, b: 2}, %{}}],
      exp_scrape: %{sum => %{%{} => 3}}
    )
  end

  test "a measurement can be computed from the event's measurements and metadata" do
    event = event()
    sum = Metrics.sum("peep.sum", event_name: event, measurement: &(&1.value * &2.factor))

    check(
      metrics: [sum],
      events: [{event, %{value: 5}, %{factor: 3}}],
      exp_scrape: %{sum => %{%{} => 15}}
    )
  end

  test "a measurement missing from the event counts as 1" do
    event = event()
    sum = Metrics.sum("peep.sum", event_name: event, measurement: :value)

    check(
      metrics: [sum],
      events: [{event, %{}, %{}}, {event, %{}, %{}}],
      exp_scrape: %{sum => %{%{} => 2}}
    )
  end

  test "a metric can have more than two tag keys" do
    event = event()
    counter = Metrics.counter("peep.counter", event_name: event, tags: [:a, :b, :c])

    check(
      metrics: [counter],
      events: [{event, %{}, %{a: 1, b: 2, c: 3}}, {event, %{}, %{a: 1, c: 3}}],
      exp_scrape: %{counter => %{%{a: 1, b: 2, c: 3} => 1, %{a: 1, c: 3} => 1}}
    )
  end

  test "metadata keys that aren't tag keys are left out" do
    for count <- 1..3 do
      event = event()
      keys = Enum.take([:a, :b, :c], count)
      counter = Metrics.counter("peep.counter", event_name: event, tags: keys)
      tags = Map.new(keys, &{&1, 1})
      without_last = Map.delete(tags, List.last(keys))

      check(
        metrics: [counter],
        events: [
          {event, %{}, Map.put(tags, :other, 1)},
          {event, %{}, Map.put(without_last, :other, 1)}
        ],
        exp_scrape: %{counter => %{tags => 1, without_last => 1}}
      )
    end
  end

  test "a tag key given twice is used once" do
    [one_event, two_event] = [event(), event()]
    one = Metrics.counter("peep.one", event_name: one_event, tags: [:a, :a])
    two = Metrics.counter("peep.two", event_name: two_event, tags: [:a, :b, :b])

    check(
      metrics: [one, two],
      events: [{one_event, %{}, %{a: 1, b: 2}}, {two_event, %{}, %{a: 1, b: 2, c: 3}}],
      exp_scrape: %{one => %{%{a: 1} => 1}, two => %{%{a: 1, b: 2} => 1}}
    )
  end

  test "a metric given twice is recorded once" do
    event = event()
    sum = Metrics.sum("peep.sum", event_name: event, measurement: :value)

    check(
      metrics: [sum, sum],
      events: [{event, %{value: 5}, %{}}],
      exp_scrape: %{sum => %{%{} => 5}}
    )
  end

  test "a storage module that can't be loaded is rejected" do
    assert_raise ArgumentError, "storage module NotAModule could not be loaded", fn ->
      Peep.Storage.insert_shape(NotAModule)
    end
  end

  test "a storage module exporting neither insert callback is rejected" do
    assert_raise ArgumentError,
                 "storage module PeepTest exports neither insert_metric/5 nor insert_metrics/3",
                 fn -> Peep.Storage.insert_shape(PeepTest) end
  end

  defp check(opts) do
    name =
      Peep.Test.start_peep!(
        storage: Keyword.get(opts, :storage, :default),
        metrics: Keyword.fetch!(opts, :metrics),
        global_tags: Keyword.get(opts, :global_tags, %{})
      )

    for {event, measurements, metadata} <- Keyword.get(opts, :events, []) do
      :telemetry.execute(event, measurements, metadata)
    end

    assert Peep.get_all_metrics(name) == Keyword.fetch!(opts, :exp_scrape)

    for event <- Keyword.get(opts, :exp_no_handlers, []) do
      assert :telemetry.list_handlers(event) == []
    end
  end

  defp event, do: [Peep.Test.fresh_id()]
end
