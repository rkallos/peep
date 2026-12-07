ExUnit.start()

Application.put_env(:peep, :test_storages, [
  :default,
  :striped,
  {Peep.Storage.Custom, 3},
  {Peep.Storage.CustomBatched, []}
])
