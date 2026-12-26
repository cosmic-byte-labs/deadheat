needs = [redis: "DEADHEAT_TEST_REDIS_URL", tls: "DEADHEAT_TEST_TLS_URL"]
ExUnit.start(exclude: for({tag, name} <- needs, !System.get_env(name), do: tag))
