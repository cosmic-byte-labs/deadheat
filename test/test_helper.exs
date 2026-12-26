exclude = if System.get_env("DEADHEAT_TEST_REDIS_URL"), do: [], else: [:redis]
ExUnit.start(exclude: exclude)
